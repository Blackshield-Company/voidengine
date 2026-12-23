package voidmcp

// Builds without make (Windows): the commands of a make target, read from the
// project's own Makefile so the list of packages and flags stays in one place.
// This is not a make: it understands the recipe lines the engine's and the
// starters' Makefiles use to run the compiler ($(ODIN) build / check / test,
// also inside `for x in LIST; do ...; done`), prerequisites and plain
// variables (= := ?= +=). Whatever else a target depends on (conditionals,
// functions, unknown variables, other shell) makes it refuse that target and
// say why; it never guesses.

import "core:fmt"
import "core:os"
import "core:strings"

// Prerequisites that are shell scripts and have no Windows part to do: the
// compiler check is odin_pin_problem, the SPIR-V is committed.
RECIPE_SKIP :: []string{"odin-version", "vk-shaders"}

@(private="file")
Var :: struct {
    value:   string,
    simple:  bool,   // := : `value` is already expanded
    problem: string, // why it cannot be used
}

@(private="file")
Rule :: struct {
    deps, lines: [dynamic]string,
    problem:     string,
}

@(private="file")
Makefile :: struct {
    vars:    map[string]Var,
    rules:   map[string]^Rule,
    problem: string, // a line that could change anything (include, eval, ...)
}

// The commands of `target` in order, or what makes it unsupported. win: -out
// names get .exe / .dll. odin: the compiler to use whatever the Makefile says
// ("" = its ODIN). Everything is allocated in the temp allocator.
recipe_commands :: proc(makefile, target: string, win: bool, odin := "") -> (cmds: [][]string, problem: string) {
    m := makefile_parse(makefile)
    if len(odin) > 0 { m.vars["ODIN"] = Var{value = odin, simple = true} }
    if len(m.problem) > 0 { return nil, m.problem }
    out := make([dynamic][]string, context.temp_allocator)
    done := make(map[string]bool, 8, context.temp_allocator)
    if p := recipe_collect(&m, target, win, len(odin) > 0, &out, &done); len(p) > 0 { return nil, p }
    if len(out) == 0 { return nil, fmt.tprintf("target %s runs no compiler command", target) }
    return out[:], ""
}

@(private="file")
makefile_parse :: proc(text: string) -> Makefile {
    m: Makefile
    m.vars = make(map[string]Var, 32, context.temp_allocator)
    m.rules = make(map[string]^Rule, 32, context.temp_allocator)
    joined, _ := strings.replace_all(text, "\r\n", "\n", context.temp_allocator)
    joined, _ = strings.replace_all(joined, "\\\n", " ", context.temp_allocator)
    rule_of :: proc(m: ^Makefile, name: string) -> ^Rule {
        if r := m.rules[name]; r != nil { return r }
        r := new(Rule, context.temp_allocator)
        r.deps = make([dynamic]string, context.temp_allocator)
        r.lines = make([dynamic]string, context.temp_allocator)
        m.rules[name] = r
        return r
    }
    refuse :: proc(m: ^Makefile, line: string) {
        if len(m.problem) == 0 { m.problem = fmt.tprintf("the Makefile needs make (%s)", clip(line)) }
    }
    current := make([dynamic]^Rule, context.temp_allocator) // the rule recipe lines belong to
    cond := 0        // open ifeq / ifdef blocks
    define := false  // inside define ... endef
    for line in strings.split_lines(joined, context.temp_allocator) {
        l := strings.trim_space(line)
        word := l
        if i := strings.index_any(l, " \t("); i >= 0 { word = l[:i] }
        if define { if word == "endef" { define = false }; continue }
        switch word { // conditionals may be indented, also inside a recipe
        case "ifeq", "ifneq", "ifdef", "ifndef":
            cond += 1
            fallthrough
        case "else", "endif":
            if word == "endif" { cond -= 1 }
            for r in current { r.problem = fmt.tprintf("its recipe is conditional (%s)", clip(l)) }
            continue
        }
        if strings.has_prefix(line, "\t") {
            if len(l) == 0 || l[0] == '#' { continue }
            if len(current) == 0 { refuse(&m, l) }
            for r in current { append(&r.lines, l) }
            continue
        }
        if h := strings.index_byte(l, '#'); h >= 0 { l = strings.trim_space(l[:h]) }
        if len(l) == 0 { continue }
        for prefix in ([]string{"export ", "override "}) { l = strings.trim_space(strings.trim_prefix(l, prefix)) }
        if word == "define" {
            define = true
            name := strings.trim_space(strings.trim_right(l[len("define"):], ":?+= \t"))
            m.vars[name] = Var{problem = "it is set with define"}
            continue
        }
        if eq := strings.index_byte(l, '='); eq > 0 {
            name := strings.trim_space(strings.trim_right(l[:eq], ":?+! \t"))
            if len(name) > 0 && !strings.contains_any(name, " \t:$") {
                if name == ".RECIPEPREFIX" { refuse(&m, l) }
                makefile_assign(&m, name, l[eq - 1], strings.trim_space(l[eq + 1:]), cond > 0)
                clear(&current)
                continue
            }
        }
        c := strings.index_byte(l, ':')
        if c <= 0 || strings.contains(l[:c], "$") {
            if word != "export" && word != "unexport" { refuse(&m, l) } // include, $(eval), undefine, a computed target ...
            continue
        }
        clear(&current)
        for name in strings.fields(l[:c], context.temp_allocator) {
            if name == ".ONESHELL" { refuse(&m, l) }
            r := rule_of(&m, name)
            append(&r.deps, ..strings.fields(l[c + 1:], context.temp_allocator))
            if cond > 0 { r.problem = "it is defined inside a conditional" }
            append(&current, r)
        }
    }
    return m
}

// NAME op VALUE; op is the character before '=' ('?', '+', ':', '!' or other).
@(private="file")
makefile_assign :: proc(m: ^Makefile, name: string, op: byte, value: string, conditional: bool) {
    old, had := m.vars[name]
    if !had && (op == '?' || op == '+') { // the environment is where make starts from
        if env := os.get_env(name, context.temp_allocator); len(env) > 0 { old, had = Var{value = env}, true }
    }
    v := Var{value = value}
    switch {
    case conditional: v = Var{problem = "it is set inside a conditional"}
    case op == '!': v = Var{problem = "it is set by a shell command"}
    case op == '?' && had: v = old
    case op == '+' && had:
        v = old
        add := value
        if old.simple && len(old.problem) == 0 { add, v.problem = recipe_expand(m, value) }
        v.value = strings.trim_space(fmt.tprintf("%s %s", old.value, add))
    case op == ':':
        v.simple = true
        v.value, v.problem = recipe_expand(m, value)
    }
    m.vars[name] = v
}

// $(NAME) and ${NAME} from the Makefile, else the environment. $$ stays (it is
// the shell's $). A function, an automatic variable or an unknown name is a
// problem, not "".
@(private="file")
recipe_expand :: proc(m: ^Makefile, text: string, depth := 0) -> (out: string, problem: string) {
    if !strings.contains(text, "$") { return text, "" }
    if depth > 16 { return "", "a variable refers to itself" }
    b := strings.builder_make(context.temp_allocator)
    for i := 0; i < len(text); i += 1 {
        if text[i] != '$' { strings.write_byte(&b, text[i]); continue }
        if i + 1 < len(text) && text[i + 1] == '$' { strings.write_string(&b, "$$"); i += 1; continue }
        end := -1
        if i + 1 < len(text) && (text[i + 1] == '(' || text[i + 1] == '{') {
            open, close := text[i + 1], text[i + 1] == '(' ? u8(')') : u8('}')
            level := 0
            for j in i + 1 ..< len(text) {
                if text[j] == open { level += 1 }
                if text[j] == close { level -= 1; if level == 0 { end = j; break } }
            }
        }
        if end < 0 { return "", fmt.tprintf("%s is not supported", clip(text[i:min(i + 2, len(text))])) }
        name := text[i + 2:end]
        if strings.contains_any(name, " \t,:$") { return "", fmt.tprintf("%s is a make function", clip(text[i:end + 1])) }
        v, known := m.vars[name]
        if !known {
            env := os.get_env(name, context.temp_allocator)
            if len(env) == 0 { return "", fmt.tprintf("$(%s) is not set", name) }
            v.value = env
            v.simple = true
        }
        if len(v.problem) > 0 { return "", fmt.tprintf("$(%s): %s", name, v.problem) }
        value := v.value
        if !v.simple {
            value, problem = recipe_expand(m, v.value, depth + 1)
            if len(problem) > 0 { return "", problem }
        }
        strings.write_string(&b, value)
        i = end
    }
    return strings.to_string(b), ""
}

@(private="file")
recipe_collect :: proc(m: ^Makefile, target: string, win, odin_given: bool, out: ^[dynamic][]string, done: ^map[string]bool) -> string {
    if done[target] { return "" }
    done[target] = true
    for skip in RECIPE_SKIP { if target == skip { return "" } }
    r := m.rules[target]
    if r == nil { return fmt.tprintf("the Makefile has no target %s", target) }
    if len(r.problem) > 0 { return fmt.tprintf("target %s needs make: %s", target, r.problem) }
    for d in r.deps { if p := recipe_collect(m, d, win, odin_given, out, done); len(p) > 0 { return p } }
    add :: proc(m: ^Makefile, target, line: string, win, odin_given: bool, out: ^[dynamic][]string) -> string {
        args, p := recipe_args(m, line, win, odin_given)
        if len(p) > 0 { return fmt.tprintf("target %s needs make: %s", target, p) }
        append(out, args)
        return ""
    }
    for raw in r.lines {
        line := strings.trim_space(strings.trim_left(raw, "@"))
        if len(line) == 0 || line[0] == '#' { continue }
        if strings.has_prefix(line, "echo ") { // only prints: nothing to run
            if strings.contains_any(line, ";|&<>`") || strings.contains(line, "$(shell") { return recipe_refusal(target, raw) }
            continue
        }
        line = strings.trim_space(strings.trim_prefix(line, "set -e;"))
        if strings.has_prefix(line, "for ") {
            // for VAR in LIST; do COMMAND; done
            in_ := strings.index(line, " in ")
            do_ := strings.index(line, "; do ")
            if in_ < 0 || do_ < in_ || !strings.has_suffix(line, "; done") { return recipe_refusal(target, raw) }
            name := strings.trim_space(line[len("for "):in_])
            body := line[do_ + len("; do "):len(line) - len("; done")]
            if !recipe_is_compiler(body) { return recipe_refusal(target, raw) }
            list, p := recipe_expand(m, line[in_ + len(" in "):do_])
            if len(p) > 0 { return fmt.tprintf("target %s needs make: %s", target, p) }
            if strings.contains_any(list, SHELL_CHARS) { return recipe_refusal(target, raw) }
            for item in strings.fields(list, context.temp_allocator) {
                if p2 := add(m, target, replace_shell_var(body, name, item), win, odin_given, out); len(p2) > 0 { return p2 }
            }
            continue
        }
        if !recipe_is_compiler(line) { return recipe_refusal(target, raw) }
        if p := add(m, target, line, win, odin_given, out); len(p) > 0 { return p }
    }
    return ""
}

// What a shell would act on; none may be left in a command that runs without one.
// (A backslash may: Windows paths.)
@(private="file")
SHELL_CHARS :: ";|&<>`\"'$*?[](){}~#"

// One plain compiler call: no shell operators, substitutions or quotes.
@(private="file")
recipe_is_compiler :: proc(line: string) -> bool {
    return strings.has_prefix(line, "$(ODIN) ") && !strings.contains_any(line, ";|&<>`\"'")
}

@(private="file")
recipe_refusal :: proc(target, line: string) -> string {
    return fmt.tprintf("target %s needs make and a shell (%s)", target, clip(line))
}

@(private="file")
clip :: proc(line: string) -> string { return len(line) > 80 ? line[:80] : line }

// $$NAME (not $$NAMES) becomes value.
@(private="file")
replace_shell_var :: proc(text, name, value: string) -> string {
    b := strings.builder_make(context.temp_allocator)
    ref := fmt.tprintf("$$%s", name)
    rest := text
    for {
        i := strings.index(rest, ref)
        if i < 0 { break }
        after := rest[i + len(ref):]
        whole := len(after) == 0 || !(after[0] == '_' || (after[0] >= '0' && after[0] <= '9') || (after[0] | 0x20 >= 'a' && after[0] | 0x20 <= 'z'))
        strings.write_string(&b, rest[:i])
        strings.write_string(&b, whole ? value : ref)
        rest = after
    }
    strings.write_string(&b, rest)
    return strings.to_string(b)
}

@(private="file")
recipe_args :: proc(m: ^Makefile, line: string, win, odin_given: bool) -> (args: []string, problem: string) {
    // the compiler first, on its own: its path may contain spaces
    odin, p1 := recipe_expand(m, "$(ODIN)")
    if len(p1) > 0 { return nil, p1 }
    if !odin_given {
        if len(odin) > 1 && odin[0] == '"' && strings.index_byte(odin[1:], '"') == len(odin) - 2 { odin = odin[1:len(odin) - 1] } else if strings.contains_any(odin, " \t") { return nil, fmt.tprintf("ODIN is more than a program name (%s); set ODIN in the environment to the compiler's path", clip(odin)) }
    }
    rest, p2 := recipe_expand(m, line[len("$(ODIN) "):])
    if len(p2) > 0 { return nil, p2 }
    if strings.contains_any(rest, SHELL_CHARS) { return nil, fmt.tprintf("a command needs a shell (%s)", clip(rest)) }
    out := make([dynamic]string, context.temp_allocator)
    append(&out, odin)
    append(&out, ..strings.fields(rest, context.temp_allocator))
    if !win { return out[:], "" }
    shared := false
    for a in out { if a == "-build-mode:shared" || a == "-build-mode:dll" { shared = true } }
    for &a in out[1:] {
        if !strings.has_prefix(a, "-out:") { continue }
        a = shared ? fmt.tprintf("%s.dll", strings.trim_suffix(strings.trim_suffix(a, ".so"), ".dll")) : exe_name(a, true)
    }
    return out[:], ""
}

// "" when `odin version` printed the pinned release (.odin-version), as
// tools/odin-version.sh decides it.
odin_pin_problem :: proc(version_output, pin: string) -> string {
    want := strings.trim_space(pin)
    if len(want) == 0 { return "" }
    v := strings.trim_space(version_output)
    if i := strings.last_index(v, " version "); i >= 0 { v = v[i + len(" version "):] }
    tag := v
    if c := strings.index_byte(tag, ':'); c >= 0 { tag = tag[:c] }
    tag = strings.trim_suffix(tag, "-nightly")
    if tag == want { return "" }
    return fmt.tprintf("Void Engine needs the pinned Odin %s, `odin version` gives %q (docs/TOOLCHAIN.md; ODIN_STRICT=0 builds anyway)", want, v)
}

// Runs a make target in root: make on Linux; on Windows the recipe's commands
// themselves, or for the two targets that are scripts, Git Bash.
run_target :: proc(s: ^Server, target: string, timeout_s: int) -> (int, string) {
    when !HOST_WINDOWS {
        return run_cmd(s, {"make", target}, timeout_s, heavy = true)
    } else {
        return run_target_windows(s, target, timeout_s)
    }
}

@(private="file")
run_target_windows :: proc(s: ^Server, target: string, timeout_s: int) -> (int, string) {
    log := strings.builder_make(context.temp_allocator)
    step :: proc(s: ^Server, log: ^strings.Builder, cmd: []string, timeout_s: int) -> int {
        code, out := run_cmd(s, cmd, timeout_s, heavy = true)
        fmt.sbprintf(log, "%s\n%s", strings.join(cmd, " ", context.temp_allocator), out)
        return code
    }
    if target == "samples" || target == "studio-check" {
        bash, ok := git_bash(s)
        if !ok { return 1, "this target is a shell script: install Git for Windows, or set VOIDMCP_BASH to its bin/bash.exe" }
        if target == "studio-check" {
            code := step(s, &log, {bash, "-c", "cd studio && ./node_modules/.bin/tsc -p tsconfig.app.json --noEmit && ./node_modules/.bin/tsc -p tsconfig.node.json --noEmit && ./node_modules/.bin/oxlint"}, timeout_s)
            return code, strings.to_string(log)
        }
        // not build-win/: ci-build.sh empties its output folder first
        dir := fmt.tprintf("%s/voidengine-samples", host_tmp())
        os.set_env("WIN_BUILD_OUT", dir)
        defer os.unset_env("WIN_BUILD_OUT")
        if code := step(s, &log, {bash, "tools/windows/ci-build.sh"}, timeout_s); code != 0 { return code, strings.to_string(log) }
        code := step(s, &log, {bash, "tools/windows/smoke.sh", dir}, timeout_s)
        return code, strings.to_string(log)
    }
    text, err := os.read_entire_file_from_path(fmt.tprintf("%s/Makefile", s.root), context.temp_allocator)
    if err != nil { return 1, fmt.tprintf("cannot read %s/Makefile (%v)", s.root, err) }
    cmds, problem := recipe_commands(string(text), target, true, odin_from_env())
    if len(problem) > 0 { return 1, problem }
    if os.get_env("ODIN_STRICT", context.temp_allocator) != "0" {
        if pin, perr := os.read_entire_file_from_path(fmt.tprintf("%s/.odin-version", s.root), context.temp_allocator); perr == nil {
            code, out := run_cmd(s, {cmds[0][0], "version"}, 60) // the compiler the build will use
            if code != 0 { return code, fmt.tprintf("cannot run %s: is its folder on PATH for the program that starts voidmcp, or $ODIN right?\n%s", cmds[0][0], out) }
            if p := odin_pin_problem(out, string(pin)); len(p) > 0 { return 1, p }
        }
    }
    // a running .exe cannot be overwritten, but it can be renamed: this lets
    // `build voidmcp` replace the server that is answering
    self, moved := fmt.tprintf("%s/voidmcp.exe", s.root), fmt.tprintf("%s/voidmcp-old.exe", s.root)
    renamed := false
    if target == "voidmcp" && os.exists(self) {
        os.remove(moved)
        renamed = os.rename(self, moved) == nil
    }
    for cmd in cmds {
        if code := step(s, &log, cmd, timeout_s); code != 0 {
            if renamed && !os.exists(self) { os.rename(moved, self) }
            return code, strings.to_string(log)
        }
    }
    return 0, strings.to_string(log)
}
