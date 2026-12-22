"""Throwaway preferences suites go through one helper (#88).

Test runs left 800+ `UserDefaults(suiteName:)` suites behind as real
preference files. Every test and RenderCheck now makes them through
`ThrowawayDefaults` (VoiceHub/Sources/VoiceCore/ThrowawayDefaults.swift),
which removes the suite and its file again. This guard fails on any other
way to make one: a raw `UserDefaults(suiteName:)`, a hand-made suite name,
or a `UserDefaults` subclass built outside the helper's own closure.

It reads whole Swift expressions, not lines (round 2): comments and string
contents are blanked first, then every call is read with its whole argument
list, across newlines. Reads sources only; runs the same on macOS and Linux.

Round 3: on macOS every suite is named by an absolute path in the helper's
own temporary folder, so cfprefsd never keeps one in ~/Library/Preferences.
The guard checks that name builder and that no test builds a suite's file
path by hand.
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HELPER = "VoiceHub/Sources/VoiceCore/ThrowawayDefaults.swift"
SCANNED = [ROOT / "VoiceHub" / "Sources", ROOT / "VoiceHub" / "Tests", ROOT / "scripts" / "fixtures"]

IDENTIFIER = re.compile(r"[A-Za-z_]\w*")
CLASS = re.compile(r"\bclass\s+([A-Za-z_]\w*)\s*:\s*([A-Za-z_][\w.]*)")
CALLEE = re.compile(r"((?:\.\s*)?[A-Za-z_][\w]*(?:\s*\.\s*[A-Za-z_]\w*)*)\s*[?!]?\s*$")
HELPER_CALL = re.compile(r"\bThrowawayDefaults\s*\.\s*(?:make|open)\s*(?:<[^>]*>)?\s*\(")
STRING_START = re.compile(r'(#*)("""|")')
ARGUMENT = re.compile(r"\s*([A-Za-z_]\w*)\s*:(?!:)\s*(.*)$", re.S)
SUITE_LABELS = ("suiteName", "suite")
DECLARATION_KEYWORDS = ("func", "case", "subscript")


def code_only(text: str) -> str:
    """`text` with every comment and the contents of every string literal
    replaced by spaces (newlines kept, so offsets and line numbers stay).
    String delimiters stay, and so does the code inside `\\( )`
    interpolations (its `\\(` and `)` are blanked, so parentheses balance)."""
    out = list(text)
    n = len(text)
    i = 0
    # Modes: ["code", paren depth] (the file, or an interpolation) and
    # ["string", hashes, multiline].
    stack = [["code", 0]]

    def blank(a: int, b: int) -> None:
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        mode = stack[-1]
        c = text[i]
        if mode[0] == "code":
            if c == "/" and text.startswith("//", i):
                end = text.find("\n", i)
                end = n if end < 0 else end
                blank(i, end)
                i = end
                continue
            if c == "/" and text.startswith("/*", i):
                depth, j = 1, i + 2
                while j < n and depth:
                    if text.startswith("/*", j):
                        depth, j = depth + 1, j + 2
                    elif text.startswith("*/", j):
                        depth, j = depth - 1, j + 2
                    else:
                        j += 1
                blank(i, j)
                i = j
                continue
            if c in '#"':
                start = STRING_START.match(text, i)
                if start:
                    stack.append(["string", len(start.group(1)), start.group(2) == '"""'])
                    i = start.end()
                    continue
            if c == "(":
                mode[1] += 1
            elif c == ")":
                if mode[1] == 0 and len(stack) > 1:
                    stack.pop()  # the end of an interpolation: back in its string
                    out[i] = " "
                    i += 1
                    continue
                mode[1] = max(0, mode[1] - 1)
            i += 1
            continue
        # In a string literal.
        _, hashes, multiline = mode
        close = ('"""' if multiline else '"') + "#" * hashes
        if text.startswith(close, i):
            stack.pop()
            i += len(close)
            continue
        escape = "\\" + "#" * hashes
        if c == "\\" and text.startswith(escape, i):
            after = i + len(escape)
            if after < n and text[after] == "(":
                blank(i, after + 1)
                stack.append(["code", 0])
                i = after + 1
                continue
            blank(i, after + 1)
            i = after + 1
            continue
        if c == "\n" and not multiline:
            stack.pop()  # an unterminated literal: never swallow the file
            i += 1
            continue
        if c != "\n":
            out[i] = " "
        i += 1
    return "".join(out)


def pairs(code: str, opening: str, closing: str) -> dict:
    """Each `opening` offset in `code` mapped to its matching `closing`."""
    found, stack = {}, []
    for index, char in enumerate(code):
        if char == opening:
            stack.append(index)
        elif char == closing and stack:
            found[stack.pop()] = index
    return found


def top_level_arguments(code: str, start: int, end: int) -> list:
    """The arguments between `(` at `start` and `)` at `end`: (label, value)."""
    found, depth, piece = [], 0, start + 1
    for index in range(start + 1, end + 1):
        char = code[index] if index < end else ","
        if char in "([{":
            depth += 1
        elif char in ")]}":
            depth -= 1
        elif char == "," and depth == 0:
            text = code[piece:index]
            match = ARGUMENT.match(text)
            found.append((match.group(1), match.group(2).strip()) if match else (None, text.strip()))
            piece = index + 1
    return found


def declared_classes(code: str) -> list:
    """(name, superclass's last name component, body) for every class."""
    braces = pairs(code, "{", "}")
    found = []
    for match in CLASS.finditer(code):
        opening = code.find("{", match.end())
        body = code[opening:braces.get(opening, opening) + 1] if opening >= 0 else ""
        found.append((match.group(1), match.group(2).split(".")[-1], body))
    return found


def subclasses_of_user_defaults(declared: list) -> set:
    """`UserDefaults` subclasses, at any depth, with a suite of their own (not
    the standard search list, `super.init(suiteName: nil)`)."""
    names = {"UserDefaults"}
    grew = True
    while grew:
        grew = False
        for name, base, _ in declared:
            if base in names and name not in names:
                names.add(name)
                grew = True
    standard = {name for name, _, body in declared
                if re.search(r"super\s*\.\s*init\s*\(\s*suiteName\s*:\s*nil\s*\)", body)}
    return names - {"UserDefaults"} - standard


def subclasses_in(text: str) -> set:
    return subclasses_of_user_defaults(declared_classes(code_only(text)))


def helper_closures(code: str, parens: dict) -> set:
    """The `{` offsets of closures handed to `ThrowawayDefaults.make/open`:
    the trailing one, or one among the call's arguments."""
    found = set()
    for match in HELPER_CALL.finditer(code):
        opening = match.end() - 1
        closing = parens.get(opening)
        if closing is None:
            continue
        depth = 0
        for index in range(opening + 1, closing):
            char = code[index]
            if char == "{" and depth == 0:
                found.add(index)
            if char in "([{":
                depth += 1
            elif char in ")]}":
                depth -= 1
        after = re.match(r"\s*\{", code[closing + 1:closing + 200])
        if after:
            found.add(closing + after.end())
    return found


def closure_names(code: str, opening: int) -> set:
    """What a helper closure calls the suite name it is handed."""
    names = {"$0"}
    head = re.match(r"\{\s*(?:\(\s*)?([A-Za-z_]\w*)\s*(?:\)\s*)?(?:->\s*[\w.?!]+\s*)?in\b", code[opening:opening + 200])
    if head and head.group(1) != "_":
        names.add(head.group(1))
    return names


def problems(path: str, text: str, subclasses: set = frozenset()) -> list:
    """Every way `text` makes a preferences suite other than the helper.
    `subclasses`: `UserDefaults` subclasses declared anywhere."""
    if path == HELPER:
        return []
    code = code_only(text)
    classes = {"UserDefaults"} | set(subclasses) | subclasses_in(text)
    parens = pairs(code, "(", ")")
    braces = pairs(code, "{", "}")
    closures = helper_closures(code, parens)
    found = []

    def where(offset: int) -> str:
        return f"{path}:{code.count(chr(10), 0, offset) + 1}"

    def innermost_brace(offset: int):
        best = None
        for opening, closing in braces.items():
            if opening < offset < closing and (best is None or opening > best):
                best = opening
        return best

    def from_helper(offset: int, values: list) -> bool:
        """Inside a helper closure (that one itself, not a closure nested in
        it) and built from the name the helper hands it."""
        brace = innermost_brace(offset)
        if brace is None or brace not in closures:
            return False
        names = closure_names(code, brace)
        return any(token in names for value in values for token in re.findall(r"\$\d+|[A-Za-z_]\w*", value))

    for opening, closing in parens.items():
        window = code[max(0, opening - 200):opening]
        arguments_text = code[opening:closing]
        if "suite" not in arguments_text and not any(name in window[-120:] for name in classes):
            continue  # cannot make a suite: no suite argument, no suite type
        callee_match = CALLEE.search(window)
        if not callee_match:
            continue
        callee = re.sub(r"\s+", "", callee_match.group(1))
        keyword = re.search(r"([A-Za-z_]\w*)\s*$", window[:callee_match.start()])
        if keyword and keyword.group(1) in DECLARATION_KEYWORDS:
            continue  # `func f(suiteName:)`, `case x(suite:)`: a declaration
        parts = callee.lstrip(".").split(".")
        if parts == ["init"] and not callee.startswith("."):
            continue  # an initializer's own declaration
        arguments = top_level_arguments(code, opening, closing)
        labels = {label: value for label, value in arguments if label}
        values = [value for _, value in arguments]
        built = parts[-2] if len(parts) >= 2 and parts[-1] == "init" else parts[-1]
        if built in classes:
            if built == "UserDefaults" and not any(label in labels for label in SUITE_LABELS):
                continue  # not a suite
            if not from_helper(opening, values):
                kind = ("raw UserDefaults(suiteName:); use ThrowawayDefaults.make" if built == "UserDefaults"
                        else f"{built} built outside ThrowawayDefaults.make/open")
                found.append(f"{where(opening)}: {kind}")
            continue
        if len(parts) == 2 and parts[0] in ("super", "self") and parts[1] == "init":
            value = labels.get("suiteName")
            if value is not None and value != "nil" and not IDENTIFIER.fullmatch(value):
                found.append(f"{where(opening)}: suite name {value!r} not from ThrowawayDefaults")
            continue  # a subclass's init forwarding the name it was given
        implicit = callee.startswith(".") and parts == ["init"]
        for label in (SUITE_LABELS if implicit else ("suiteName",)):
            value = labels.get(label)
            if value is None or value == "nil" or from_helper(opening, [value]):
                continue
            found.append(f"{where(opening)}: suite name {value!r} not from ThrowawayDefaults")
    return sorted(set(found), key=lambda line: (int(line.split(":")[1]), line))


def swift_files():
    for folder in SCANNED:
        for path in sorted(folder.rglob("*.swift")):
            if ".build" in path.parts:
                continue
            yield path.relative_to(ROOT).as_posix(), path.read_text(encoding="utf-8")


def all_declared(files) -> list:
    return [entry for _, text in files for entry in declared_classes(code_only(text))]


PROBE = "VoiceHub/Tests/VoiceCoreTests/Probe.swift"
# The only lines outside the helper that name Library/Preferences: the
# helper's own tests, watching it and asserting a file is not there.
OWN_TEST_PREFERENCES = {'return try realHome() + "/Library/Preferences"',
                        'XCTAssertFalse(path.contains("/Library/Preferences/"), path)'}
# A suite's file built by hand: `\(suite).plist`, `suite + ".plist"`.
SUITE_PLIST = re.compile(r"\\\(\s*(?:self\.)?\w*[Ss]uite\w*\s*\)\.plist|\b\w*[Ss]uite\w*\s*\+\s*\"\.plist\"")


def uncommented_lines(text: str) -> str:
    """`text` without its `//` comment lines (string literals kept)."""
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("//"))


class ThrowawayDefaultsGuardTests(unittest.TestCase):
    def test_no_suite_is_made_outside_the_helper(self) -> None:
        files = list(swift_files())
        subclasses = subclasses_of_user_defaults(all_declared(files))
        self.assertTrue({"Suite", "RefusingDefaults", "DiskDefaults", "BufferedDefaults", "InMemoryDefaults"} <= subclasses,
                        subclasses)
        found = [problem for path, text in files for problem in problems(path, text, subclasses)]
        self.assertEqual(found, [], "\n".join(found))

    def test_every_helper_suite_drops_writes_after_remove(self) -> None:
        # Round 2: `make`/`open` take only `ThrowawayDefaults.Suite` and its
        # subclasses, which drop every write once the suite is removed.
        declared = all_declared(swift_files())
        own = subclasses_of_user_defaults(declared)  # with a suite of their own
        direct = sorted(name for name, base, _ in declared if base == "UserDefaults" and name in own)
        self.assertEqual(direct, ["Suite"], "a UserDefaults subclass not built on ThrowawayDefaults.Suite")
        helper = re.sub(r"\s+", " ", code_only((ROOT / HELPER).read_text(encoding="utf-8")))
        for needle in ("make<Defaults: Suite>", "open<Defaults: Suite>", "class Suite: UserDefaults"):
            self.assertIn(needle, helper, needle)

    def test_the_helper_removes_only_the_file_on_macos(self) -> None:
        text = (ROOT / HELPER).read_text(encoding="utf-8")
        code = code_only(text)
        self.assertIn("XDG_CONFIG_HOME", text)
        for needle in ("removeRegularFile(suiteFile(suite).path)", "made.remove(suite)", "removed.insert(suite)"):
            self.assertIn(needle, code, needle)
        uncommented = uncommented_lines(text)
        self.assertNotIn("CFFIXED_USER_HOME", uncommented, "cfprefsd ignores it")
        remove = code[code.index("static func remove("):code.index("static var unremoved")]
        # Every preferences call in `remove` is in its Linux-only branch; the
        # macOS branch only refuses names outside the helper's folder.
        branches = re.search(r"#if !canImport\(Darwin\)(.*?)#else(.*?)#endif", remove, re.S)
        self.assertIsNotNone(branches)
        linux, darwin_branch = branches.group(1), branches.group(2)
        self.assertIn("removePersistentDomain(forName: suite)", linux)
        self.assertIn("guard isInFolder(suite) else { return }", re.sub(r"\s+", " ", darwin_branch))
        darwin = remove.replace(branches.group(0), "") + darwin_branch
        for call in ("removePersistentDomain", "synchronize", "removeObject", "CFPreferences", "UserDefaults(",
                     "Suite("):
            self.assertNotIn(call, darwin, f"{call} reaches cfprefsd on macOS")

    def test_macos_suite_names_are_absolute_paths_in_the_helpers_folder(self) -> None:
        # Round 3: a suite named by an absolute path keeps its plist there,
        # never in ~/Library/Preferences (where deleting it raced cfprefsd).
        text = (ROOT / HELPER).read_text(encoding="utf-8")
        uncommented = uncommented_lines(text)
        self.assertIn('static let folderName = "VoiceHub-ThrowawayDefaults"', uncommented)
        self.assertRegex(uncommented, r"folder = try ownFolder\(in: FileManager\.default\.temporaryDirectory\.path\)")
        self.assertIn("mkdir(folder, 0o700)", uncommented)
        for refusal in ("is a link", "is not a folder", "is not this user's", "is open to others"):
            self.assertIn(refusal, uncommented, refusal)
        self.assertIn("_ = prune(folder, now: Date())", uncommented)
        self.assertNotIn("Library/Preferences", uncommented, "the helper never names ~/Library/Preferences")
        self.assertNotIn("getpwuid", uncommented, "the helper needs no home folder any more")
        start = uncommented.index("static func newSuite(")
        builder = uncommented[start:uncommented.index("\n    }\n", start)]
        branches = re.search(r"#if canImport\(Darwin\)(.*?)#else(.*?)#endif", builder, re.S)
        self.assertIsNotNone(branches, builder)
        darwin = [line.strip() for line in branches.group(1).strip().splitlines()]
        self.assertEqual(darwin, ['let suite = "\\(folder)/\\(name)"'], "macOS names must be <folder>/<label>.<UUID>")
        self.assertEqual(branches.group(2).strip(), "let suite = name", "Linux names stay <label>.<UUID>")
        self.assertIn('let name = "\\(label).\\(UUID().uuidString)"', builder)
        self.assertIn("precondition(isLabel(label)", builder)
        file = uncommented[uncommented.index("static func suiteFile("):]
        darwin_match = re.search(r"#if canImport\(Darwin\)(.*?)#else", file, re.S)
        assert darwin_match is not None, file
        darwin_file = darwin_match.group(1)
        self.assertIn('return URL(fileURLWithPath: "\\(suite).plist")', darwin_file)
        self.assertIn("precondition(isInFolder(suite)", darwin_file)

    def test_no_test_builds_a_preferences_path_from_a_suite_name(self) -> None:
        # Round 3: the helper's `suiteFile` is the only map from a suite to its
        # file. The one `Library/Preferences` outside it is the leftover watch
        # in ThrowawayDefaultsTests (where a plain-named suite would land).
        own_tests = "VoiceHub/Tests/VoiceCoreTests/ThrowawayDefaultsTests.swift"
        found = []
        for path, text in swift_files():
            if path == HELPER:
                continue
            for number, line in enumerate(text.splitlines(), 1):
                if line.lstrip().startswith("//"):
                    continue
                if "Library/Preferences" in line and not (path == own_tests and line.strip() in OWN_TEST_PREFERENCES):
                    found.append(f"{path}:{number}: hard-coded Library/Preferences")
                if path != own_tests and SUITE_PLIST.search(line):
                    found.append(f"{path}:{number}: a suite's file built by hand; use ThrowawayDefaults.suiteFile")
        self.assertEqual(found, [], "\n".join(found))
        for line in ('let p = home + "/Library/Preferences/\\(suite).plist"', 'let p = "\\(suiteName).plist"',
                     'let p = dir + "/" + suite + ".plist"'):
            self.assertTrue("Library/Preferences" in line or SUITE_PLIST.search(line), line)

    def test_every_former_suite_now_uses_the_helper(self) -> None:
        # The suites #88 found left behind on the Mac, and the rest of their kind.
        uses = {path: text.count("ThrowawayDefaults.") for path, text in swift_files()}
        for path in ("VoiceHub/Sources/VoiceCore/RenderCheck.swift",
                     "VoiceHub/Tests/VoiceCoreTests/MacrosTests.swift",
                     "VoiceHub/Tests/VoiceCoreTests/ThemeTests.swift",
                     "VoiceHub/Tests/VoiceCoreTests/SettingsRegistryTests.swift",
                     "VoiceHub/Tests/TicToolsThemeTests/TicToolsThemeTests.swift",
                     "VoiceHub/Tests/VoiceCoreTests/ServerPathTestSupport.swift",
                     "VoiceHub/Tests/VoiceCoreTests/SpeechServerPersistenceTests.swift"):
            self.assertGreater(uses.get(path, 0), 0, path)
        registry = (ROOT / "VoiceHub/Tests/VoiceCoreTests/SettingsRegistryTests.swift").read_text(encoding="utf-8")
        # In memory since #34, checked against the platform before removal.
        memory = '{ TestDefaults(suite: $0, storage: .memory) }'
        self.assertIn(f'ThrowawayDefaults.make("voicehub.fake-settings-backend") {memory}', registry)
        self.assertIn(f'ThrowawayDefaults.make("voicehub.server-registry") {memory}', registry)
        self.assertIn("backend.close()", registry)
        self.assertIn("throwaway.defaults.checkNothingReachedThePlatform(", registry)

    def assertCaught(self, text: str, name: str, subclasses: set = frozenset()) -> None:
        self.assertNotEqual(problems(PROBE, text, subclasses), [], name)

    def assertAllowed(self, text: str, name: str, subclasses: set = frozenset()) -> None:
        self.assertEqual(problems(PROBE, text, subclasses), [], name)

    def test_the_guard_catches_every_other_way(self) -> None:
        bad = {
            "raw": 'let d = UserDefaults(suiteName: "x")!',
            "raw init": "let d = UserDefaults.init(suiteName: name)",
            "spaced": "let d = UserDefaults( suiteName : name)",
            "literal to a subclass": 'let d = Probe(suiteName: "VoiceHub.X.\\(UUID())")',
            "hand-made super name": 'override init() { super.init(suiteName: "x.\\(UUID().uuidString)")! }',
            "subclass outside the helper": "final class Probe: UserDefaults {}\nlet p = Probe(suiteName: name)",
            "custom init outside": "final class Probe: UserDefaults { init(s: String) { super.init(suiteName: s)! } }\nlet p = Probe(s: n)",
            # Review pass 1 (P3): whole expressions, across lines.
            "multiline raw": "let d = UserDefaults(\n    suiteName:\n        name\n)!",
            "raw in a closure over lines": "let all = names.map { UserDefaults(\n suiteName: $0\n)! }",
            "subclass .init(suite:)": "let r = RefusingDefaults.init(suite: name)",
            "implicit member init": "let d: UserDefaults = .init(suiteName: name)!",
            "an initializer reference": "let make = UserDefaults.init(suiteName:)",
            "raw inside an interpolation": 'print("\\(UserDefaults(suiteName: name)!)")',
            "a nested closure's $0, not the helper's": (
                'let x = ThrowawayDefaults.make("X") { _ in names.map { UserDefaults(suiteName: $0) }.first! }'),
            "a literal inside the helper closure": 'let x = ThrowawayDefaults.make("X") { _ in UserDefaults(suiteName: "fixed") }',
            "a subclass of a subclass": ("final class Probe: UserDefaults {}\nfinal class Deeper: Probe {}\n"
                                         "let d = Deeper(suiteName: name)"),
            "a subclass of the helper's Suite": "final class Probe: ThrowawayDefaults.Suite {}\nlet p = Probe(suiteName: n)",
            "the helper's Suite itself": "let d = ThrowawayDefaults.Suite(suiteName: name)",
        }
        for name, text in bad.items():
            self.assertCaught(text, name, {"RefusingDefaults", "Suite"})
        # A subclass declared in another file is still caught, on one line or several.
        self.assertCaught("let r = RefusingDefaults(suite: s)", "declared elsewhere", {"RefusingDefaults"})
        self.assertCaught("let r = RefusingDefaults(\n    suite: s\n)", "declared elsewhere, multiline", {"RefusingDefaults"})

    def test_the_guard_allows_the_helper_and_ordinary_code(self) -> None:
        good = {
            "helper": 'let (d, s) = ThrowawayDefaults.make("VoiceHub.X")',
            "subclass via helper": ("final class Probe: UserDefaults { init(s: String) { super.init(suiteName: s)! } }\n"
                                    'let p = ThrowawayDefaults.make("X") { Probe(s: $0) }'),
            "inherited init via helper": ("final class Probe: UserDefaults {}\n"
                                          'let p = ThrowawayDefaults.make("X") { Probe(suiteName: $0) }'),
            # Review pass 1 (P3): a legitimate helper closure over several lines.
            "multiline helper closure": 'let x = ThrowawayDefaults.make("X") {\n    UserDefaults(suiteName: $0)\n}',
            "multiline helper call and closure": ('let x = ThrowawayDefaults.make(\n    "X"\n) {\n'
                                                  "    UserDefaults(\n        suiteName: $0\n    )\n}"),
            "named closure parameter": 'let x = ThrowawayDefaults.make("X") { name in RefusingDefaults(suite: name) }',
            "closure among the arguments": "let d = ThrowawayDefaults.open(suite, { RefusingDefaults(suite: $0) })",
            "ternary of two helper calls": ("let made: (defaults: UserDefaults, suite: String) = notifying\n"
                                            "    ? ThrowawayDefaults.make(label) { NotifyingDefaults(suiteName: $0) }\n"
                                            "    : ThrowawayDefaults.make(label)"),
            "standard search list": "final class Probe: UserDefaults { init() { super.init(suiteName: nil)! } }\nlet p = Probe()",
            "reading a domain": "let saved = defaults.persistentDomain(forName: suiteName)",
            "a doc comment": "/// never `UserDefaults(suiteName:)` by hand",
            "a block comment over lines": "/* never\n   UserDefaults(suiteName: name)\n */",
            "a string": 'let message = "UserDefaults(suiteName: x) is refused"',
            "a multiline string": 'let message = """\n    UserDefaults(\n      suiteName: x)\n    """',
            "a raw string": 'let message = #"UserDefaults(suiteName: "x")"#',
            "declarations": "func open(suiteName: String) -> Bool { true }\ninit(suite: String) { }",
            "the standard defaults": "let d = UserDefaults.standard\nlet n = UserDefaults.didChangeNotification",
        }
        for name, text in good.items():
            self.assertAllowed(text, name, {"RefusingDefaults", "NotifyingDefaults"})
        self.assertEqual(problems(HELPER, "let d = UserDefaults(suiteName: suite)"), [])

    def test_the_problem_names_the_line_the_call_starts_on(self) -> None:
        found = problems(PROBE, "let a = 1\n/* x\n y */\nlet d = UserDefaults(\n    suiteName:\n        name\n)!")
        self.assertEqual(found, [f"{PROBE}:4: raw UserDefaults(suiteName:); use ThrowawayDefaults.make"])

    def test_comments_and_strings_are_blanked_but_offsets_stay(self) -> None:
        text = 'a // c\nb = "s\\"t\\(x(1))u" /* d /* e */ f */ g\n#"r"#'
        code = code_only(text)
        self.assertEqual(len(code), len(text))
        self.assertEqual(code.count("\n"), text.count("\n"))
        self.assertNotIn("c", code.split("\n")[0])
        self.assertIn("x(1)", code)
        self.assertEqual(code.count("("), code.count(")"), code)
        for gone in "studer":
            self.assertNotIn(gone, code.replace("x(1)", ""), gone)
        self.assertIn("g", code)


if __name__ == "__main__":
    unittest.main()
