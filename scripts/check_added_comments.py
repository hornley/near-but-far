import argparse
import ast
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import tokenize
import tomllib
from pathlib import Path

from tree_sitter_language_pack import get_parser


PARSER_BY_SUFFIX = {
    ".swift": "swift",
    ".rs": "rust",
    ".py": "python",
    ".sh": "bash",
    ".bash": "bash",
    ".zsh": "bash",
    ".entitlements": "xml",
    ".strings": "c",
    ".toml": "toml",
    ".yaml": "yaml",
    ".yml": "yaml",
    ".xml": "xml",
    ".json": "json",
    ".c": "c",
    ".h": "c",
    ".m": "objc",
    ".mm": "objc",
    ".lock": "toml",
}
SUPPORTED_NAMES = {".gitignore"}
SCHEME_SUFFIX = ".xcscheme"
OPENSTEP_SUFFIX = ".pbxproj"
CODE_CONFIG_SUFFIXES = {
    ".swift", ".rs", ".py", ".sh", ".bash", ".zsh", ".toml", ".yaml", ".yml",
    ".json", ".c", ".h", ".m", ".mm", ".cc", ".cpp", ".hpp", ".hh", ".modulemap",
    ".plist", ".xml", ".xcscheme", ".pbxproj", ".gitignore", ".ini", ".cfg", ".conf",
    ".properties", ".gradle", ".js", ".jsx", ".ts", ".tsx", ".java", ".kt", ".kts",
    ".go", ".rb", ".php", ".css", ".scss", ".html", ".sql", ".dart", ".mjs", ".cjs",
    ".lock",
}
PROSE_SUFFIXES = {".md", ".markdown", ".rst", ".adoc", ".txt"}
BINARY_SUFFIXES = {
    ".a", ".bmp", ".car", ".dylib", ".framework", ".gif", ".icns", ".ico", ".jpeg", ".jpg",
    ".mov", ".mp3", ".mp4", ".pdf", ".png", ".so", ".tiff", ".webp", ".xcassets", ".zip",
}


def run_git(*args):
    result = subprocess.run(["git", *args], check=False, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise RuntimeError(result.stderr.decode("utf-8", "replace").strip())
    return result.stdout


def changed_files(base, include_working_tree):
    ending = ["--name-status", "-z", "--find-renames", base]
    if not include_working_tree:
        ending.append("HEAD")
    raw = run_git("diff", *ending).decode("utf-8", "surrogateescape").split("\0")
    files = {}
    i = 0
    while i < len(raw) and raw[i]:
        status = raw[i]
        i += 1
        if status.startswith("R") or status.startswith("C"):
            old_path, new_path = raw[i], raw[i + 1]
            i += 2
            files[new_path] = (old_path, new_path)
        else:
            path = raw[i]
            i += 1
            if status != "D":
                files[path] = (path, path)
    if include_working_tree:
        status_data = run_git("status", "--porcelain=v1", "-z", "--untracked-files=all").decode("utf-8", "surrogateescape").split("\0")
        i = 0
        while i < len(status_data) and status_data[i]:
            entry = status_data[i]
            i += 1
            code, path = entry[:2], entry[3:]
            if code[0] in "RC" or code[1] in "RC":
                old_path = status_data[i]
                i += 1
                files.setdefault(path, (old_path, path))
            elif "D" not in code:
                files.setdefault(path, (path, path))
    return files


def added_lines(base, base_text, path, base_path):
    old_text = ""
    try:
        old_text = run_git("show", f"{base}:{base_path}").decode("utf-8", "replace")
    except RuntimeError:
        pass
    return diff_added_lines(old_text, base_text)


def diff_added_lines(old_text, new_text):
    import difflib
    old_lines = old_text.splitlines()
    new_lines = new_text.splitlines()
    matcher = difflib.SequenceMatcher(a=old_lines, b=new_lines, autojunk=False)
    added = set()
    for tag, _, _, start, end in matcher.get_opcodes():
        if tag in {"insert", "replace"}:
            added.update(range(start + 1, end + 1))
    return added


def tree_sitter_comment_lines(text, language):
    parser = get_parser(language)
    tree = parser.parse(text)
    if tree.root_node().has_error():
        raise ValueError(f"{language} syntax has parse errors")
    found = []
    stack = [tree.root_node()]
    while stack:
        node = stack.pop()
        kind = node.kind().lower()
        if "comment" in kind:
            found.extend(range(node.start_position().row + 1, node.end_position().row + 2))
        stack.extend(node.child(index) for index in range(node.child_count()))
    return found


def c_family_comments(text, language):
    mode = {"c": "c", "objc": "objective-c++"}[language]
    result = subprocess.run(
        ["clang", "-cc1", "-x", mode, "-dump-raw-tokens", "-"],
        input=text.encode("utf-8"), stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
    )
    if result.returncode or result.stdout:
        raise ValueError("clang raw lexer failed")
    output = result.stderr.decode("utf-8")
    token_end = re.compile(r"\t(?: \[.*?\]\t)?\t?Loc=<<stdin>:(\d+):(\d+)>\n", re.DOTALL)
    source = text.encode("utf-8")
    starts = [0] + [i + 1 for i, byte in enumerate(source) if byte == 10]
    tokens = []
    cursor = 0
    for match in token_end.finditer(output):
        token = output[cursor:match.start()]
        kind, separator, spelling = token.partition(" '")
        if separator and kind.endswith("string_literal"):
            raw_start = re.match(r'(?:u8|u|U|L)?R"([^ ()\\\t\r\n]{0,16})\(', spelling)
            if raw_start:
                terminator = ")" + raw_start.group(1) + '"'
                end = spelling.find(terminator, raw_start.end())
                if end < 0 or spelling[:end + len(terminator)] + "'" != spelling:
                    continue
        if token.startswith("comment '/*") and not token.endswith("*/'"):
            continue
        if not separator or not spelling.endswith("'") or not re.fullmatch(r"[a-z_][a-z_0-9]*", kind):
            raise ValueError("unrecognized clang raw token output")
        line, column = map(int, match.groups())
        if line < 1 or line > len(starts) or column < 1:
            raise ValueError("invalid clang raw token location")
        tokens.append((kind, starts[line - 1] + column - 1))
        cursor = match.end()
    if cursor != len(output) or (source and not tokens):
        raise ValueError("incomplete clang raw token output")
    comments = []
    for index, (kind, start) in enumerate(tokens):
        end = tokens[index + 1][1] if index + 1 < len(tokens) else len(source)
        if start > end or end > len(source):
            raise ValueError("invalid clang raw token range")
        spelling = source[start:end]
        if kind == "unknown" and re.sub(rb"\\[ \t\v\f]*\r?\n", b"", spelling).strip():
            raise ValueError("unrecognized or unterminated C-family token")
        if kind == "comment":
            comments.append((source[:start].count(b"\n") + 1, spelling.decode("utf-8")))
    return comments


def python_comment_lines(text):
    found = []
    for token in tokenize.generate_tokens(iter(text.splitlines(keepends=True)).__next__):
        if token.type == tokenize.COMMENT:
            found.append(token.start[0])
    try:
        tree = ast.parse(text)
    except SyntaxError as error:
        raise ValueError(f"python syntax has parse errors: {error}") from error
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
            body = getattr(node, "body", [])
            if body and isinstance(body[0], ast.Expr) and isinstance(body[0].value, ast.Constant):
                value = body[0].value
                if isinstance(value.value, str):
                    found.extend(range(value.lineno, getattr(value, "end_lineno", value.lineno) + 1))
    return found


def python_docstrings(text):
    source = text.encode("utf-8")
    line_starts = [0]
    line_starts.extend(index + 1 for index, value in enumerate(source) if value == 10)
    contents = []
    try:
        tree = ast.parse(text)
    except SyntaxError as error:
        raise ValueError(f"python syntax has parse errors: {error}") from error
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
            body = getattr(node, "body", [])
            if body and isinstance(body[0], ast.Expr) and isinstance(body[0].value, ast.Constant) and isinstance(body[0].value.value, str):
                value = body[0].value
                start = line_starts[value.lineno - 1] + value.col_offset
                end = line_starts[value.end_lineno - 1] + value.end_col_offset
                contents.append(source[start:end].decode("utf-8"))
    return contents


def openstep_comment_lines(text):
    found = []
    i = 0
    line = 1
    quote = False
    escaped = False
    while i < len(text):
        character = text[i]
        if character == "\n":
            line += 1
            escaped = False
            i += 1
            continue
        if quote:
            if escaped:
                escaped = False
            elif character == "\\":
                escaped = True
            elif character == '"':
                quote = False
            i += 1
            continue
        if character == '"':
            quote = True
            i += 1
            continue
        if character == "/" and i + 1 < len(text) and text[i + 1] in "/*":
            start = line
            if text[i + 1] == "/":
                while i < len(text) and text[i] != "\n":
                    i += 1
            else:
                i += 2
                while i < len(text) and not text.startswith("*/", i):
                    if text[i] == "\n":
                        line += 1
                    i += 1
                i = min(len(text), i + 2)
            found.extend(range(start, line + 1))
            continue
        i += 1
    return found


def modulemap_comment_lines(text):
    found = []
    i = 0
    line = 1
    quote = False
    escaped = False
    while i < len(text):
        character = text[i]
        if character == "\n":
            line += 1
            i += 1
            continue
        if quote:
            if escaped:
                escaped = False
            elif character == "\\":
                escaped = True
            elif character == '"':
                quote = False
            i += 1
            continue
        if character == '"':
            quote = True
            i += 1
            continue
        if text.startswith("//", i):
            found.append(line)
            while i < len(text) and text[i] != "\n":
                i += 1
            continue
        if text.startswith("/*", i):
            start = line
            i += 2
            while i < len(text) and not text.startswith("*/", i):
                if text[i] == "\n":
                    line += 1
                i += 1
            found.extend(range(start, line + 1))
            i = min(len(text), i + 2)
            continue
        i += 1
    return found


def delimited_comment_contents(text):
    contents = []
    i = 0
    quote = False
    escaped = False
    while i < len(text):
        character = text[i]
        if quote:
            if escaped:
                escaped = False
            elif character == "\\":
                escaped = True
            elif character == '"':
                quote = False
            i += 1
            continue
        if character == '"':
            quote = True
            i += 1
            continue
        if text.startswith("//", i):
            end = text.find("\n", i)
            if end < 0:
                end = len(text)
            contents.append(text[i:end])
            i = end
            continue
        if text.startswith("/*", i):
            end = text.find("*/", i + 2)
            if end < 0:
                end = len(text)
                contents.append(text[i:end])
                break
            end += 2
            contents.append(text[i:end])
            i = end
            continue
        i += 1
    return contents


def xml_comment_lines(text):
    return tree_sitter_comment_lines(text, "xml")


def supported_language(path):
    name = Path(path).name
    suffix = Path(path).suffix.lower()
    if name.startswith("requirements") and name.endswith(".txt"):
        return "requirements"
    if name in SUPPORTED_NAMES:
        return "gitignore" if name == ".gitignore" else "shell"
    if suffix == SCHEME_SUFFIX:
        return "xml"
    if suffix == OPENSTEP_SUFFIX:
        return "openstep"
    if suffix == ".plist":
        return "plist"
    if suffix == ".modulemap":
        return "modulemap"
    return PARSER_BY_SUFFIX.get(suffix)


def is_prose(path):
    name = Path(path).name
    return Path(path).suffix.lower() in PROSE_SUFFIXES and not (name.startswith("requirements") and name.endswith(".txt"))


def is_known_binary(path, content):
    return Path(path).suffix.lower() in BINARY_SUFFIXES or b"\0" in content


def comment_lines(path, text):
    language = supported_language(path)
    if language in {"c", "objc"}:
        return [line for start, comment in c_family_comments(text, language) for line in range(start, start + comment.count("\n") + 1)]
    if language == "python":
        return python_comment_lines(text)
    if language == "gitignore":
        return [number for number, line in enumerate(text.splitlines(), 1) if line.lstrip().startswith("#")]
    if language == "shell":
        return tree_sitter_comment_lines(text, "bash")
    if language == "openstep":
        return openstep_comment_lines(text)
    if language == "modulemap":
        return modulemap_comment_lines(text)
    if language == "xml":
        return xml_comment_lines(text)
    if language == "plist":
        plistlib.loads(text.encode())
        return xml_comment_lines(text)
    if language == "toml":
        tomllib.loads(text)
        return tree_sitter_comment_lines(text, "toml")
    if language == "requirements":
        found = []
        for number, line in enumerate(text.splitlines(), 1):
            quote = None
            escaped = False
            for index, character in enumerate(line):
                if quote:
                    if escaped:
                        escaped = False
                    elif character == "\\":
                        escaped = True
                    elif character == quote:
                        quote = None
                elif character in "'\"":
                    quote = character
                elif character == "#" and (index == 0 or line[index - 1].isspace()):
                    found.append(number)
                    break
        return found
    if language == "json":
        json.loads(text)
        return []
    if language:
        return tree_sitter_comment_lines(text, language)
    return []


def comment_contents(path, text):
    language = supported_language(path)
    if language in {"c", "objc"}:
        return [comment for _, comment in c_family_comments(text, language)]
    if language == "modulemap":
        return delimited_comment_contents(text)
    if language == "openstep":
        return delimited_comment_contents(text)
    if language == "gitignore":
        return [line.strip() for line in text.splitlines() if line.lstrip().startswith("#")]
    if language == "requirements":
        return [text.splitlines()[line - 1].split("#", 1)[1].strip() for line in comment_lines(path, text)]
    if language == "python":
        contents = [token.string for token in tokenize.generate_tokens(iter(text.splitlines(keepends=True)).__next__) if token.type == tokenize.COMMENT]
        contents.extend(python_docstrings(text))
        return contents
    parser = get_parser("xml" if language == "plist" else language)
    tree = parser.parse(text)
    if tree.root_node().has_error():
        raise ValueError(f"{language} syntax has parse errors")
    contents = []
    stack = [tree.root_node()]
    while stack:
        node = stack.pop()
        if "comment" in node.kind().lower():
            contents.append(text.encode("utf-8")[node.start_byte():node.end_byte()].decode("utf-8", "replace"))
        stack.extend(node.child(index) for index in range(node.child_count()))
    return contents


def check(base, include_working_tree):
    failures = []
    files = changed_files(base, include_working_tree)
    for path, (old_path, _) in files.items():
        try:
            content = Path(path).read_bytes() if include_working_tree else run_git("show", f"HEAD:{path}")
        except RuntimeError as error:
            failures.append(f"{path}: unable to read changed file: {error}")
            continue
        if is_known_binary(path, content) or is_prose(path):
            continue
        language = supported_language(path)
        if not language:
            failures.append(f"{path}: unsupported changed code/config type")
            continue
        try:
            text = content.decode("utf-8")
            try:
                run_git("show", f"{base}:{old_path}")
                existed = True
            except RuntimeError:
                existed = False
            lines = added_lines(base, text, path, old_path) if existed else set(range(1, len(text.splitlines()) + 1))
            old_text = run_git("show", f"{base}:{old_path}").decode("utf-8", "replace") if existed else ""
            old_comments = comment_contents(path, old_text) if existed else []
            new_comments = comment_contents(path, text)
            remaining = list(old_comments)
            added_comments = []
            for comment in new_comments:
                if comment in remaining:
                    remaining.remove(comment)
                else:
                    added_comments.append(comment)
            candidate_lines = set(comment_lines(path, text)) & lines
            bad = sorted(candidate_lines) if added_comments else []
            failures.extend(f"{path}:{line}: added comment or docstring" for line in bad)
        except Exception as error:
            failures.append(f"{path}: unable to parse supported syntax: {error}")
    return failures


def self_check():
    fixtures = {
        "sample.swift": ('let url = "https://example.test/a//b"\n', 'let url = "https://example.test/a//b"\n// forbidden\n'),
        "sample.rs": ('let url = "https://example.test/a//b";\n', 'let url = "https://example.test/a//b";\n// forbidden\n'),
        "sample.py": ('value = "https://example.test/a#b"\n', '# forbidden\nvalue = "https://example.test/a#b"\n'),
        "sample.sh": ('value="https://example.test/a#b"\n', 'value="https://example.test/a#b"\n# forbidden\n'),
        "sample.toml": ('url = "https://example.test/a#b"\n', 'url = "https://example.test/a#b"\n# forbidden\n'),
        "sample.xml": ('<root value="https://example.test/a"/>\n', '<!-- forbidden --><root/>\n'),
        "sample.yaml": ('url: "https://example.test/a#b"\n', 'url: "https://example.test/a#b"\n# forbidden\n'),
        "sample.json": ('{"url":"https://example.test/a//b"}\n', '{"url":"https://example.test/a//b" // forbidden}\n'),
        "sample.plist": ('<?xml version="1.0"?><plist><dict/></plist>\n', '<?xml version="1.0"?><!-- forbidden --><plist><dict/></plist>\n'),
        "sample.c": ('const char *url = "https://example.test/a//b";\n', 'const char *url = "https://example.test/a//b";\n// forbidden\n'),
        "sample.h": ('const char *url = "https://example.test/a//b";\n', 'const char *url = "https://example.test/a//b";\n/* forbidden */\n'),
        "sample.modulemap": (
            'framework module Example {\n  header "https://example.test/a//b.h"\n  export *\n}\n',
            'framework module Example {\n  header "Example.h"\n  /* forbidden\n     block */\n  export *\n}\n',
        ),
        "project.pbxproj": ('// !$*UTF8*$!\n{ value = "https://example.test/a//b"; /* keep */ }\n', '// !$*UTF8*$!\n{ value = "https://example.test/a//b"; /* forbidden */ }\n'),
        "sample.xcscheme": ('<Scheme url="https://example.test/a"/>\n', '<!-- forbidden --><Scheme/>\n'),
        ".gitignore": ('build/\n', 'build/\n# forbidden\n'),
        "requirements.txt": ('package @ https://example.test/package.whl#sha256=abc\n', 'package @ https://example.test/package.whl#sha256=abc\n# forbidden\n'),
        "sample.m": ('int value = 1;\n', 'int value = 1;\n// forbidden\n'),
        "sample.mm": ('int value = 1;\n', 'int value = 1;\n/* forbidden */\n'),
    }
    continued = '#define VALUE first \\  \n second\nint identi\\\nfier = 1;\nconst char *value = "some\\\n text";\n'
    for name in ("sample.c", "sample.h", "sample.m", "sample.mm"):
        if comment_lines(name, continued):
            raise AssertionError(f"{name}: continued code detected as a comment")
        with_comments = continued + '#if 0\nint hidden = 1; \\\n // hidden\n#endif\n/* block\n comment */\n'
        if comment_lines(name, with_comments) != [9, 11, 12]:
            raise AssertionError(f"{name}: comments after continuations have incorrect physical lines: {comment_lines(name, with_comments)}")
        for invalid in ('int value; /* unterminated', 'int value = `;'):
            try:
                comment_lines(name, invalid)
            except ValueError:
                pass
            else:
                raise AssertionError(f"{name}: invalid raw token was accepted")
    for prefix in ("", "u8", "u", "U", "L"):
        for raw in (False, True):
            if raw:
                literal = prefix + 'R"tag(text\t [fake]\tLoc=<<stdin>:1:1>\ncomment \'/* fake */\'\t\tLoc=<<stdin>:1:1>\nmore)tag"'
            else:
                literal = prefix + '"text // fake /* fake */"'
            source = 'auto value = ' + literal + ';\n'
            expected = source.count("\n") + 1
            if comment_lines("sample.mm", source):
                raise AssertionError(f"{prefix} raw={raw}: string detected as a comment")
            if comment_lines("sample.mm", source + '// forbidden\n') != [expected]:
                raise AssertionError(f"{prefix} raw={raw}: comment after string was missed")
        character = "auto value = " + prefix + "'x';\n// forbidden\n"
        if comment_lines("sample.mm", character) != [2]:
            raise AssertionError(f"{prefix}: comment after character was missed")
    fake_block = '/* text\t [fake]\tLoc=<<stdin>:1:1>\n more */\n'
    if comment_lines("sample.mm", fake_block) != [1, 2]:
        raise AssertionError("block comment with location text was missed")
    from unittest.mock import patch
    for malformed in (b"garbage", b"raw_identifier 'int'\t\tLoc=<<stdin>:99:1>\n", b"raw_identifier 'int'"):
        with patch("subprocess.run") as run:
            run.return_value.returncode = 0
            run.return_value.stdout = b""
            run.return_value.stderr = malformed
            try:
                c_family_comments("int", "c")
            except ValueError:
                pass
            else:
                raise AssertionError("malformed raw lexer output was accepted")
    python_docstrings = {
        "module": '"""forbidden"""\nvalue = 1\n',
        "class": 'class Example:\n    """forbidden"""\n',
        "function": 'def example():\n    """forbidden"""\n',
        "async function": 'async def example():\n    """forbidden"""\n',
    }
    python_accepted = {
        "module": '"""accepted"""\nvalue = 1\n',
        "class": 'class Example:\n    """accepted"""\n',
        "function": 'def example():\n    """accepted"""\n',
        "async function": 'async def example():\n    """accepted"""\n',
    }
    with tempfile.TemporaryDirectory(prefix="comment-gate-") as directory:
        root = Path(directory)
        for name, (accepted, rejected) in fixtures.items():
            accept_lines = comment_lines(name, accepted)
            if accept_lines and name != "project.pbxproj":
                raise AssertionError(f"{name}: accepted fixture detected comments")
            if name == "sample.json":
                continue
            reject_lines = comment_lines(name, rejected)
            if not reject_lines:
                raise AssertionError(f"{name}: rejected fixture did not detect a comment")
        if not modulemap_comment_lines('framework module Example {\n  header "Example.h" // forbidden\n}\n'):
            raise AssertionError("modulemap line comment fixture did not detect a comment")
        multiline = 'framework module Example {\n  /* existing\n     text */\n}\n'
        if modulemap_comment_lines(multiline) != [2, 3]:
            raise AssertionError("modulemap block comment fixture did not mark every occupied line")
        if 3 not in diff_added_lines(multiline, multiline.replace("     text */", "     inserted text */")):
            raise AssertionError("modulemap inserted block text fixture did not mark the changed line")
        if comment_contents("sample.swift", "let value = 1 // keep\n") != comment_contents("sample.swift", "let value = 2 // keep\n"):
            raise AssertionError("unchanged inline comment changed when code changed")
        for name, before, after in (
            ("project.pbxproj", 'value = 1 /* keep */;\n', 'value = 2 /* keep */;\n'),
            ("sample.modulemap", 'header "A.h" /* keep */\n', 'header "B.h" /* keep */\n'),
        ):
            if comment_contents(name, before) != comment_contents(name, after):
                raise AssertionError(f"{name}: unchanged inline comment changed when code changed")
        python_before = '"""module keep"""\nclass Example:\n    """class keep"""\n    def run(self):\n        """function keep"""\n        return 1\n'
        python_after = python_before.replace("return 1", "return 2")
        if comment_contents("sample.py", python_before) != comment_contents("sample.py", python_after):
            raise AssertionError("python docstrings changed when body code changed")
        for scope, text in python_docstrings.items():
            if not comment_lines("sample.py", text) or not comment_lines("sample.py", python_accepted[scope]):
                raise AssertionError(f"python {scope} docstring fixture did not detect a docstring")
        try:
            comment_lines("sample.json", '{"value": 1 // invalid comment}\n')
        except json.JSONDecodeError:
            pass
        else:
            raise AssertionError("json comment syntax did not produce the expected parse error")
        source = root / "source"
        source.mkdir()
        subprocess.run(["git", "init", "-q", str(source)], check=True)
        subprocess.run(["git", "-C", str(source), "config", "user.email", "check@example.test"], check=True)
        subprocess.run(["git", "-C", str(source), "config", "user.name", "Comment Gate"], check=True)
        header = 'enum Status\n#ifdef __cplusplus\n  : int\n#endif\n { Value = 0 };\n#if 0\nconst char *url = "https://example.test/a//b";\n#endif\n'
        (source / "conditional.h").write_text(header)
        (source / "before.swift").write_text('// baseline comment\nlet value = "ok"\n')
        (source / "changed.swift").write_text('let value = "before"\n')
        (source / "inline.swift").write_text('let value = 1 // keep\n')
        (source / "inline.pbxproj").write_text('// !$*UTF8*$!\n{ value = 1 /* keep */; }\n')
        (source / "inline.modulemap").write_text('framework module Example {\n  header "A.h" /* keep */\n}\n')
        (source / "docstrings.py").write_text('"""module keep"""\nclass Example:\n    """class keep"""\n    def run(self):\n        """function keep"""\n        return 1\n')
        (source / "block.modulemap").write_text('framework module Existing {\n  /* existing\n     text */\n}\n')
        subprocess.run(["git", "-C", str(source), "add", "before.swift", "changed.swift", "inline.swift", "inline.pbxproj", "inline.modulemap", "docstrings.py", "block.modulemap", "conditional.h"], check=True)
        subprocess.run(["git", "-C", str(source), "commit", "-qm", "base"], check=True)
        base = subprocess.check_output(["git", "-C", str(source), "rev-parse", "HEAD"], text=True).strip()
        (source / "before.swift").rename(source / "renamed.swift")
        subprocess.run(["git", "-C", str(source), "add", "-A"], check=True)
        subprocess.run(["git", "-C", str(source), "commit", "-qm", "rename"], check=True)
        (source / "renamed.swift").write_text('// baseline comment\nlet value = "ok!"\n')
        (source / "new.py").write_text('value = "ok"\n')
        (source / "GeneratedOutput.rs").write_text('let value = "ok";\n// generated comment\n')
        (source / "changed.swift").write_text('let value = "after"\n// newly added comment\n')
        (source / "inline.swift").write_text('let value = 2 // keep\n')
        (source / "inline.pbxproj").write_text('// !$*UTF8*$!\n{ value = 2 /* keep */; }\n')
        (source / "inline.modulemap").write_text('framework module Example {\n  header "B.h" /* keep */\n}\n')
        (source / "docstrings.py").write_text('"""module keep"""\nclass Example:\n    """class keep"""\n    def run(self):\n        """function keep"""\n        return 2\n')
        (source / "block.modulemap").write_text('framework module Existing {\n  /* existing\n     inserted text */\n}\n')
        (source / "conditional.h").write_text(header.replace("#endif\n {", "#endif\n {").replace("#endif\n", "// forbidden\n#endif\n", 1))
        (source / "broken.h").write_text("int value; /* unterminated")
        (source / "malformed.json").write_text('{"value": 1 // invalid}\n')
        (source / "new.tsx").write_text('const value = 1;\n')
        (source / "unknown.lua").write_text('-- unsupported\n')
        (source / "unknown.ps1").write_text('# unsupported\n')
        (source / "Makefile").write_text('VALUE = 1\n# unsupported\n')
        (source / "Podfile").write_text('platform :ios, "17.0"\n# unsupported\n')
        (source / "settings.xcconfig").write_text('VALUE = 1\n// unsupported\n')
        (source / "extensionless").write_text('#!/bin/sh\n')
        (source / ".env").write_text('VALUE=1\n')
        (source / "notes.md").write_text('# ordinary prose\n')
        subprocess.run(["git", "-C", str(source), "add", "-A"], check=True)
        (source / "untracked.yaml").write_text('value: "ok"\n')
        original = Path.cwd()
        os.chdir(source)
        try:
            files = changed_files(base, True)
            expected = {"renamed.swift", "new.py", "GeneratedOutput.rs", "untracked.yaml", "changed.swift", "inline.swift", "malformed.json", "new.tsx", "unknown.lua", "unknown.ps1", "extensionless", ".env", "notes.md", "Makefile", "Podfile", "settings.xcconfig"}
            if not expected.issubset(files):
                raise AssertionError(f"change discovery missed {expected - set(files)}")
            if files["renamed.swift"][0] != "before.swift":
                raise AssertionError("local modification overwrote the renamed base path")
            findings = check(base, True)
            if not any("conditional.h:4: added comment" in finding for finding in findings):
                raise AssertionError("conditional C++ header comment was not rejected")
            if not any("broken.h: unable to parse supported syntax" in finding for finding in findings):
                raise AssertionError("unterminated C-family comment was not rejected")
            if not any("GeneratedOutput.rs" in finding for finding in findings):
                raise AssertionError("generated code comment was not rejected")
            if not any("changed.swift:2" in finding for finding in findings):
                raise AssertionError("added comment in a changed file was not rejected")
            if any("inline.swift:" in finding for finding in findings):
                raise AssertionError("unchanged trailing inline comment was reported after code changed")
            for unchanged in ("inline.pbxproj", "inline.modulemap", "docstrings.py"):
                if any(f"{unchanged}:" in finding for finding in findings):
                    raise AssertionError(f"{unchanged}: unchanged comment was reported after code changed")
            if not any("block.modulemap:3" in finding for finding in findings):
                raise AssertionError("inserted text inside an existing modulemap block comment was not rejected")
            if not any("malformed.json: unable to parse supported syntax" in finding for finding in findings):
                raise AssertionError("check() did not report malformed supported syntax as a parse failure")
            if any("renamed.swift:1" in finding for finding in findings):
                raise AssertionError("preexisting comment was reported")
            if not any("new.tsx: unsupported changed code/config type" in finding for finding in findings):
                raise AssertionError("unsupported changed code type did not fail explicitly")
            for unsupported in ("unknown.lua", "unknown.ps1", "extensionless", ".env", "Makefile", "Podfile", "settings.xcconfig"):
                if not any(f"{unsupported}: unsupported changed code/config type" in finding for finding in findings):
                    raise AssertionError(f"{unsupported}: unsupported changed text type did not fail explicitly")
            if any("notes.md:" in finding for finding in findings):
                raise AssertionError("ordinary prose document was not skipped")
        finally:
            os.chdir(original)
    print(f"self-check passed: {len(fixtures)} syntax fixtures and change discovery")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base")
    parser.add_argument("--include-working-tree", action="store_true")
    parser.add_argument("--self-check", action="store_true")
    args = parser.parse_args()
    if args.self_check:
        self_check()
        return 0
    if not args.base:
        parser.error("--base is required")
    failures = check(args.base, args.include_working_tree)
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    print("no added comments or docstrings found")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
