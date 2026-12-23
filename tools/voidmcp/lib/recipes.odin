package voidmcp

// Builds without make (Windows): the commands of a make target, read from the
// project's own Makefile so the list of packages and flags stays in one place.
// This is not a make: it understands the recipe lines the engine's and the
// starters' Makefiles use to run the compiler ($(ODIN) build / check / test,
// also inside `for x in LIST; do ...; done`), prerequisites and simple
// variables, and refuses a target that needs anything else.

import "core:fmt"
import "core:os"
import "core:strings"

// Prerequisites that are shell scripts and have no Windows part to do: the
// compiler check is odin_pin_problem, the SPIR-V is committed.
RECIPE_SKIP :: []string{"odin-version", "vk-shaders"}

@(private="file")
Makefile :: struct {
    vars:    map[string]string,
    deps:    map[string][]string,
    recipes: map[string][]string,
}

// The commands of `target` in order, or what makes it unsupported. win: -out
// names get .exe / .dll. Everything is allocated in the temp allocator.
recipe_commands :: proc(makefile, target: string, win: bool) -> (cmds: [][]string, problem: string) {
    m := makefile_parse(makefile)
    out := make([dynamic][]string, context.temp_allocator)
    done := make(map[string]bool, 8, context.temp_allocator)
    if p := recipe_collect(&m, target, win, &out, &done); len(p) > 0 { return nil, p }
    if len(out) == 0 { return nil, fmt.tprintf("target %s runs no compiler command", target) }
    return out[:], ""
}

@(private="file")
makefile_parse :: proc(text: string) -> Makefile {
    m: Makefile
    m.vars = make(map[string]string, 32, context.temp_allocator)
    m.deps = make(map[string][]string, 32, context.temp_allocator)
    m.recipes = make(map[string][]string, 32, context.temp_allocator)
    joined, _ := strings.replace_all(text, "\r\n", "\n", context.temp_allocator)
    joined, _ = strings.replace_all(joined, "\\\n", " ", context.temp_allocator)
    target := ""
    lines := make([dynamic]string, context.temp_allocator)
    flush :: proc(m: ^Makefile, target: string, lines: ^[dynamic]string) {
        if len(target) > 0 && len(lines) > 0 { m.recipes[target] = lines[:] }
        lines^ = make([dynamic]string, context.temp_allocator)
    }
    for line in strings.split_lines(joined, context.temp_allocator) {
        if strings.has_prefix(line, "\t") {
            append(&lines, strings.trim_space(line))
            continue
        }
        l := strings.trim_space(line)
        if len(l) == 0 || l[0] == '#' { continue }
        flush(&m, target, &lines)
        target = ""
        if eq := strings.index_byte(l, '='); eq > 0 {
            name := strings.trim_space(strings.trim_right(l[:eq], ":?+ \t"))
            if !strings.contains_any(name, " :$") {
                value := strings.trim_space(l[eq + 1:])
                if l[eq - 1] == '?' { // set in the environment wins
                    if env := os.get_env(name, context.temp_allocator); len(env) > 0 { value = env }
                }
                m.vars[name] = value
                continue
            }
        }
        if c := strings.index_byte(l, ':'); c > 0 {
            target = strings.trim_space(l[:c])
            if target == ".PHONY" { target = ""; continue }
            deps := strings.fields(l[c + 1:], context.temp_allocator)
            if len(deps) > 0 || target not_in m.deps { m.deps[target] = deps }
        }
    }
    flush(&m, target, &lines)
    return m
}

// $(NAME) from the Makefile; an unknown name or a function gives "".
@(private="file")
recipe_expand :: proc(m: ^Makefile, text: string, depth := 0) -> string {
    if depth > 8 || !strings.contains(text, "$(") { return text }
    b := strings.builder_make(context.temp_allocator)
    rest := text
    for {
        i := strings.index(rest, "$(")
        if i < 0 { break }
        end, level := -1, 0
        for j in i + 1 ..< len(rest) {
            if rest[j] == '(' { level += 1 }
            if rest[j] == ')' { level -= 1; if level == 0 { end = j; break } }
        }
        if end < 0 { break }
        strings.write_string(&b, rest[:i])
        strings.write_string(&b, recipe_expand(m, m.vars[rest[i + 2:end]], depth + 1))
        rest = rest[end + 1:]
    }
    strings.write_string(&b, rest)
    return strings.to_string(b)
}

@(private="file")
recipe_collect :: proc(m: ^Makefile, target: string, win: bool, out: ^[dynamic][]string, done: ^map[string]bool) -> string {
    if done[target] { return "" }
    done[target] = true
    for skip in RECIPE_SKIP { if target == skip { return "" } }
    if target not_in m.deps { return fmt.tprintf("the Makefile has no target %s", target) }
    for d in m.deps[target] { if p := recipe_collect(m, d, win, out, done); len(p) > 0 { return p } }
    for raw in m.recipes[target] {
        line := strings.trim_left(raw, "@-")
        if len(line) == 0 || line[0] == '#' || strings.has_prefix(line, "echo ") { continue }
        line = strings.trim_space(strings.trim_prefix(line, "set -e;"))
        if strings.has_prefix(line, "for ") {
            // for VAR in LIST; do COMMAND; done
            in_ := strings.index(line, " in ")
            do_ := strings.index(line, "; do ")
            if in_ < 0 || do_ < in_ || !strings.has_suffix(line, "; done") { return recipe_refusal(target, raw) }
            name := fmt.tprintf("$$%s", strings.trim_space(line[len("for "):in_]))
            body := line[do_ + len("; do "):len(line) - len("; done")]
            if !recipe_is_compiler(body) { return recipe_refusal(target, raw) }
            for item in strings.fields(recipe_expand(m, line[in_ + len(" in "):do_]), context.temp_allocator) {
                one, _ := strings.replace_all(body, name, item, context.temp_allocator)
                append(out, recipe_args(m, one, win))
            }
            continue
        }
        if !recipe_is_compiler(line) { return recipe_refusal(target, raw) }
        append(out, recipe_args(m, line, win))
    }
    return ""
}

// One plain compiler call: no shell operators, substitutions or quotes.
@(private="file")
recipe_is_compiler :: proc(line: string) -> bool {
    return strings.has_prefix(line, "$(ODIN) ") && !strings.contains_any(line, ";|&<>`\"'")
}

@(private="file")
recipe_refusal :: proc(target, line: string) -> string {
    return fmt.tprintf("target %s needs make and a shell (%s)", target, len(line) > 80 ? line[:80] : line)
}

@(private="file")
recipe_args :: proc(m: ^Makefile, line: string, win: bool) -> []string {
    args := strings.fields(recipe_expand(m, line), context.temp_allocator)
    if !win { return args }
    shared := false
    for a in args { if a == "-build-mode:shared" || a == "-build-mode:dll" { shared = true } }
    for &a in args {
        if !strings.has_prefix(a, "-out:") { continue }
        a = shared ? fmt.tprintf("%s.dll", strings.trim_suffix(strings.trim_suffix(a, ".so"), ".dll")) : exe_name(a, true)
    }
    return args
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
    cmds, problem := recipe_commands(string(text), target, true)
    if len(problem) > 0 { return 1, problem }
    if os.get_env("ODIN_STRICT", context.temp_allocator) != "0" {
        if pin, perr := os.read_entire_file_from_path(fmt.tprintf("%s/.odin-version", s.root), context.temp_allocator); perr == nil {
            code, out := run_cmd(s, {"odin", "version"}, 60)
            if code != 0 { return code, fmt.tprintf("cannot run odin: is its folder on PATH for the program that starts voidmcp?\n%s", out) }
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
