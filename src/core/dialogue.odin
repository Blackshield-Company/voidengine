package voidengine

// Dialogue scripts: visual novels, RPG conversations, tutorials, cutscenes.
// A small line-based script language, a runner with choices, variables and
// conditions, a stage (background + portrait slots) the script drives, a
// typewriter reveal, a backlog and save / load of the whole state.
//
// Script (one statement per line; leading spaces ignored; '#' comments):
//   @label                  a jump target
//   Name: text              a spoken line ("Name" shows in the name box)
//   > text                  narration (no speaker)
//   * text -> label         a choice; consecutive '*' lines form one menu
//   * text -> label ? cond  ... shown only when cond holds
//   set var = 3 / set var += 1 / set var -= 2
//   if cond -> label        jump when cond holds
//   goto label
//   bg name                 background (the game maps names to images)
//   show name [slot] [expr] portrait in slot left | center | right (default center)
//   hide name | hide slot
//   cmd anything ...        passed to the game untouched (sounds, effects)
//   end
// Conditions: `var`, `!var`, `var OP number` with OP one of == != < <= > >=
// (unset variables are 0). In text, {var} is replaced by its value.
//
//   script, errs := dialogue_parse(source)     // errs: unknown labels, bad lines
//   r: Dialogue_Runner; dialogue_start(&r, &script, "start")
//   loop: switch dialogue_state(&r) { .Line: show r.speaker / r.text, dialogue_advance
//                                       .Choice: show dialogue_choices, dialogue_choose(i)
//                                       .End: done }
// The script's strings are slices of `source`: keep the source alive.

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Dialogue_Op :: enum u8 { Say, Choice, Set, If, Goto, Bg, Show, Hide, Cmd, End }

Dialogue_Stmt :: struct {
    op:      Dialogue_Op,
    speaker: string, // Say
    text:    string, // Say / Choice text, Cmd line
    label:   string, // Choice / If / Goto target
    cond:    string, // Choice / If condition ("" = always)
    var:     string, // Set
    set_op:  u8,     // '=', '+', '-'
    value:   int,
    name:    string, // Bg / Show / Hide
    slot:    int,    // Show / Hide: 0 left, 1 center, 2 right, -1 by name
    expr:    string, // Show
    line:    int,    // source line (1-based) for errors
}

Dialogue_Script :: struct {
    stmts:  [dynamic]Dialogue_Stmt,
    labels: map[string]int, // label -> statement index
}

dialogue_script_destroy :: proc(s: ^Dialogue_Script) { delete(s.stmts); delete(s.labels); s^ = {} }

DIALOGUE_SLOTS :: 3

dialogue_slot_parse :: proc(s: string) -> (int, bool) {
    switch s {
    case "left": return 0, true
    case "center", "centre": return 1, true
    case "right": return 2, true
    }
    return -1, false
}

// Parse a script; `errors` lists bad lines and jumps to unknown labels (the
// script is still usable: bad lines are skipped).
dialogue_parse :: proc(source: string, allocator := context.allocator) -> (s: Dialogue_Script, errors: [dynamic]string) {
    s.stmts = make([dynamic]Dialogue_Stmt, allocator)
    s.labels = make(map[string]int, allocator = allocator)
    errors = make([dynamic]string, allocator)
    src := source
    ln := 0
    for raw in strings.split_lines_iterator(&src) {
        ln += 1
        l := strings.trim_space(raw)
        if len(l) == 0 || l[0] == '#' { continue }
        st := Dialogue_Stmt{line = ln}
        word, rest := l, ""
        if i := strings.index_byte(l, ' '); i >= 0 { word, rest = l[:i], strings.trim_space(l[i + 1:]) }
        switch {
        case l[0] == '@':
            s.labels[strings.trim_space(l[1:])] = len(s.stmts)
            continue
        case l[0] == '>':
            st.op, st.text = .Say, strings.trim_space(l[1:])
        case l[0] == '*':
            body := strings.trim_space(l[1:])
            arrow := strings.index(body, "->")
            if arrow < 0 { append(&errors, fmt.aprintf("line %d: choice without -> label", ln, allocator = allocator)); continue }
            st.op, st.text = .Choice, strings.trim_space(body[:arrow])
            target := strings.trim_space(body[arrow + 2:])
            if q := strings.index_byte(target, '?'); q >= 0 { st.cond = strings.trim_space(target[q + 1:]); target = strings.trim_space(target[:q]) }
            st.label = target
        case word == "set":
            st.op = .Set
            parts := strings.fields(rest, context.temp_allocator)
            if len(parts) != 3 { append(&errors, fmt.aprintf("line %d: set VAR = N", ln, allocator = allocator)); continue }
            st.var = parts[0]
            switch parts[1] { case "=": st.set_op = '='; case "+=": st.set_op = '+'; case "-=": st.set_op = '-'; case: append(&errors, fmt.aprintf("line %d: set needs = += -=", ln, allocator = allocator)); continue }
            v, ok := strconv.parse_int(parts[2])
            if !ok { append(&errors, fmt.aprintf("line %d: set needs a number", ln, allocator = allocator)); continue }
            st.value = v
            st.var = rest[:len(parts[0])]
        case word == "if":
            arrow := strings.index(rest, "->")
            if arrow < 0 { append(&errors, fmt.aprintf("line %d: if without -> label", ln, allocator = allocator)); continue }
            st.op, st.cond, st.label = .If, strings.trim_space(rest[:arrow]), strings.trim_space(rest[arrow + 2:])
        case word == "goto":
            st.op, st.label = .Goto, rest
        case word == "bg":
            st.op, st.name = .Bg, rest
        case word == "show":
            st.op = .Show
            parts := strings.fields(rest, context.temp_allocator)
            if len(parts) == 0 { append(&errors, fmt.aprintf("line %d: show NAME [slot] [expr]", ln, allocator = allocator)); continue }
            st.name = parts[0] // fields are slices of the source
            st.slot = 1
            k := 1
            if len(parts) > 1 { if sl, ok := dialogue_slot_parse(parts[1]); ok { st.slot = sl; k = 2 } }
            if len(parts) > k { st.expr = parts[k] }
        case word == "hide":
            st.op, st.name, st.slot = .Hide, rest, -1
            if sl, ok := dialogue_slot_parse(rest); ok { st.slot = sl }
        case word == "cmd":
            st.op, st.text = .Cmd, rest
        case l == "end":
            st.op = .End
        case:
            colon := strings.index_byte(l, ':')
            if colon <= 0 { append(&errors, fmt.aprintf("line %d: not a statement: %s", ln, l, allocator = allocator)); continue }
            st.op, st.speaker, st.text = .Say, strings.trim_space(l[:colon]), strings.trim_space(l[colon + 1:])
        }
        append(&s.stmts, st)
    }
    for st in s.stmts {
        if (st.op == .Choice || st.op == .If || st.op == .Goto) && st.label not_in s.labels {
            append(&errors, fmt.aprintf("line %d: unknown label %q", st.line, st.label, allocator = allocator))
        }
    }
    return
}

Dialogue_State :: enum u8 { Line, Choice, End }

Dialogue_Line :: struct { speaker, text: string }

Dialogue_Runner :: struct {
    script:   ^Dialogue_Script,
    pc:       int,
    state:    Dialogue_State,
    speaker:  string,
    text:     string,           // the current line with {vars} filled in (owned)
    choices:  [dynamic]int,     // statement indices of the visible choices
    vars:     map[string]int,
    bg:       string,
    slots:    [DIALOGUE_SLOTS]struct { name, expr: string },
    cmds:     [dynamic]string,  // `cmd` lines since the last call (cleared by dialogue_take_cmds)
    history:  [dynamic]Dialogue_Line, // backlog (owned texts)
    shown:    f32,              // typewriter: characters revealed
    lines:    int,              // lines shown
    chosen:   int,              // choices made
}

dialogue_runner_destroy :: proc(r: ^Dialogue_Runner) {
    delete(r.text)
    delete(r.choices)
    for k in r.vars { delete(k) }
    delete(r.vars)
    delete(r.cmds)
    for h in r.history { delete(h.text) }
    delete(r.history)
    r^ = {}
}

dialogue_var :: proc(r: ^Dialogue_Runner, name: string) -> int { return r.vars[name] or_else 0 }

dialogue_set_var :: proc(r: ^Dialogue_Runner, name: string, v: int) {
    if name in r.vars { r.vars[name] = v; return }
    r.vars[strings.clone(name)] = v
}

// Evaluate a condition: "var", "!var", "var OP n".
dialogue_eval :: proc(r: ^Dialogue_Runner, cond: string) -> bool {
    c := strings.trim_space(cond)
    if len(c) == 0 { return true }
    if c[0] == '!' { return dialogue_var(r, strings.trim_space(c[1:])) == 0 }
    ops := [?]string{"==", "!=", "<=", ">=", "<", ">"}
    for op in ops {
        if i := strings.index(c, op); i > 0 {
            a := dialogue_var(r, strings.trim_space(c[:i]))
            b, _ := strconv.parse_int(strings.trim_space(c[i + len(op):]))
            switch op {
            case "==": return a == b
            case "!=": return a != b
            case "<=": return a <= b
            case ">=": return a >= b
            case "<": return a < b
            case ">": return a > b
            }
        }
    }
    return dialogue_var(r, c) != 0
}

// Replace {var} with values.
dialogue_format :: proc(r: ^Dialogue_Runner, text: string, allocator := context.allocator) -> string {
    if strings.index_byte(text, '{') < 0 { return strings.clone(text, allocator) }
    b := strings.builder_make(allocator)
    i := 0
    for i < len(text) {
        if text[i] == '{' {
            if j := strings.index_byte(text[i:], '}'); j > 0 {
                fmt.sbprintf(&b, "%d", dialogue_var(r, text[i + 1:i + j]))
                i += j + 1
                continue
            }
        }
        strings.write_byte(&b, text[i])
        i += 1
    }
    return strings.to_string(b)
}

dialogue_start :: proc(r: ^Dialogue_Runner, s: ^Dialogue_Script, label: string) -> bool {
    r.script = s
    pc, ok := s.labels[label]
    if !ok { r.state = .End; return false }
    r.pc = pc
    dialogue_run(r)
    return true
}

// Execute statements from pc until a line, a menu or the end.
@(private="file")
dialogue_run :: proc(r: ^Dialogue_Runner) {
    s := r.script
    clear(&r.choices)
    for steps := 0; steps < 100000; steps += 1 {
        if r.pc >= len(s.stmts) { r.state = .End; return }
        st := s.stmts[r.pc]
        switch st.op {
        case .Say:
            delete(r.text)
            r.speaker = st.speaker
            r.text = dialogue_format(r, st.text)
            r.state = .Line
            r.shown = 0
            r.lines += 1
            append(&r.history, Dialogue_Line{speaker = r.speaker, text = strings.clone(r.text)})
            r.pc += 1
            return
        case .Choice:
            for r.pc < len(s.stmts) && s.stmts[r.pc].op == .Choice {
                if dialogue_eval(r, s.stmts[r.pc].cond) { append(&r.choices, r.pc) }
                r.pc += 1
            }
            if len(r.choices) > 0 { r.state = .Choice; return }
        case .Set:
            v := dialogue_var(r, st.var)
            switch st.set_op { case '=': v = st.value; case '+': v += st.value; case '-': v -= st.value }
            dialogue_set_var(r, st.var, v)
            r.pc += 1
        case .If:
            if dialogue_eval(r, st.cond) { r.pc = s.labels[st.label] or_else len(s.stmts) } else { r.pc += 1 }
        case .Goto:
            r.pc = s.labels[st.label] or_else len(s.stmts)
        case .Bg:
            r.bg = st.name
            r.pc += 1
        case .Show:
            for &sl, i in r.slots { if i != st.slot && sl.name == st.name { sl = {} } } // one place per character
            r.slots[st.slot] = {st.name, st.expr}
            r.pc += 1
        case .Hide:
            for &sl, i in r.slots { if i == st.slot || sl.name == st.name { sl = {} } }
            r.pc += 1
        case .Cmd:
            append(&r.cmds, st.text)
            r.pc += 1
        case .End:
            r.state = .End
            return
        }
    }
    r.state = .End // runaway loop guard
}

dialogue_state :: proc(r: ^Dialogue_Runner) -> Dialogue_State { return r.state }

// The visible choices' texts (temp allocated).
dialogue_choices :: proc(r: ^Dialogue_Runner, allocator := context.temp_allocator) -> []string {
    out := make([]string, len(r.choices), allocator)
    for c, i in r.choices { out[i] = r.script.stmts[c].text }
    return out
}

// Next line (finishing the typewriter first counts as a press: returns false then).
dialogue_advance :: proc(r: ^Dialogue_Runner) -> bool {
    if r.state != .Line { return false }
    if !dialogue_revealed(r) { r.shown = f32(utf8.rune_count_in_string(r.text)); return false }
    dialogue_run(r)
    return true
}

dialogue_choose :: proc(r: ^Dialogue_Runner, index: int) -> bool {
    if r.state != .Choice || index < 0 || index >= len(r.choices) { return false }
    st := r.script.stmts[r.choices[index]]
    append(&r.history, Dialogue_Line{speaker = "", text = fmt.aprintf("> %s", st.text)})
    r.chosen += 1
    r.pc = r.script.labels[st.label] or_else len(r.script.stmts)
    dialogue_run(r)
    return true
}

// Typewriter: reveal `cps` characters per second; returns the visible prefix.
dialogue_reveal :: proc(r: ^Dialogue_Runner, dt, cps: f32) -> string {
    n := utf8.rune_count_in_string(r.text)
    r.shown = min(r.shown + dt * cps, f32(n))
    k := int(r.shown)
    i := 0
    for _ in 0 ..< k { _, w := utf8.decode_rune_in_string(r.text[i:]); i += w }
    return r.text[:i]
}

dialogue_revealed :: proc(r: ^Dialogue_Runner) -> bool { return int(r.shown) >= utf8.rune_count_in_string(r.text) }

// `cmd` lines run since the last call (the game plays sounds, shakes...).
dialogue_take_cmds :: proc(r: ^Dialogue_Runner, allocator := context.temp_allocator) -> []string {
    out := slice.clone(r.cmds[:], allocator)
    clear(&r.cmds)
    return out
}

// ---------------------------------------------------------------------------
// Save / load: position, variables (sorted), stage, counters, backlog. The
// statement index is only valid for the same script; DIALOGUE_SAVE_VERSION
// guards the layout, the script hash the content.
// ---------------------------------------------------------------------------

dialogue_script_hash :: proc(s: ^Dialogue_Script) -> u64 {
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    for st in s.stmts {
        ser_write_u8(&w, u8(st.op))
        ser_write_string(&w, st.text)
        ser_write_string(&w, st.label)
        ser_write_string(&w, st.speaker)
        ser_write_string(&w, st.cond)
        ser_write_string(&w, st.var)
        ser_write_u8(&w, st.set_op)
        ser_write_u64(&w, transmute(u64)st.value)
        ser_write_string(&w, st.name)
        ser_write_i32(&w, i32(st.slot))
        ser_write_string(&w, st.expr)
    }
    return ser_hash(w.buf[:])
}

// Saves written before conditions, assignments and stage details joined the
// hash remain loadable; new saves use the complete semantic hash above.
@(private="file")
dialogue_script_hash_legacy :: proc(s: ^Dialogue_Script) -> u64 {
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    for st in s.stmts { ser_write_u8(&w, u8(st.op)); ser_write_string(&w, st.text); ser_write_string(&w, st.label); ser_write_string(&w, st.speaker) }
    return ser_hash(w.buf[:])
}

dialogue_save :: proc(r: ^Dialogue_Runner, w: ^Ser_Writer) {
    ser_write_u64(w, dialogue_script_hash(r.script))
    // the statement that produced the current line / menu: re-run from there on load
    ser_write_i32(w, i32(dialogue_resume_pc(r)))
    keys := make([dynamic]string, context.temp_allocator)
    for k in r.vars { append(&keys, k) }
    slice.sort(keys[:])
    ser_write_u32(w, u32(len(keys)))
    for k in keys { ser_write_string(w, k); ser_write_i32(w, i32(r.vars[k])) }
    ser_write_string(w, r.bg)
    for sl in r.slots { ser_write_string(w, sl.name); ser_write_string(w, sl.expr) }
    ser_write_i32(w, i32(r.lines)); ser_write_i32(w, i32(r.chosen))
    ser_write_u32(w, u32(len(r.history)))
    for h in r.history { ser_write_string(w, h.speaker); ser_write_string(w, h.text) }
}

// Where the current state came from: the Say before pc, or the first choice of the menu.
@(private="file")
dialogue_resume_pc :: proc(r: ^Dialogue_Runner) -> int {
    switch r.state {
    case .Line: return r.pc - 1
    case .Choice: return r.choices[0] if len(r.choices) > 0 else r.pc
    case .End: return len(r.script.stmts)
    }
    return r.pc
}

dialogue_load :: proc(r: ^Dialogue_Runner, s: ^Dialogue_Script, data: []u8) -> bool {
    rd := ser_reader(data)
    stored_hash := ser_read_u64(&rd)
    if stored_hash != dialogue_script_hash(s) && stored_hash != dialogue_script_hash_legacy(s) { return false }
    pc := int(ser_read_i32(&rd))
    if pc < 0 || pc > len(s.stmts) { return false }
    next := Dialogue_Runner{script = s}
    n := int(ser_read_u32(&rd))
    if rd.err || n > len(data) { return false }
    for _ in 0 ..< n {
        k := ser_read_string(&rd)
        dialogue_set_var(&next, k, int(ser_read_i32(&rd)))
    }
    // stage names point into the script source when they match a statement;
    // keep them as script slices so nothing dangles
    intern :: proc(s: ^Dialogue_Script, v: string) -> string {
        if len(v) == 0 { return "" }
        for st in s.stmts {
            if st.name == v { return st.name }
            if st.expr == v { return st.expr }
        }
        return ""
    }
    next.bg = intern(s, ser_read_string(&rd))
    for &sl in next.slots { sl.name = intern(s, ser_read_string(&rd)); sl.expr = intern(s, ser_read_string(&rd)) }
    next.lines = int(ser_read_i32(&rd)); next.chosen = int(ser_read_i32(&rd))
    hn := int(ser_read_u32(&rd))
    if rd.err || hn > len(data) { dialogue_runner_destroy(&next); return false }
    for _ in 0 ..< hn {
        sp := ser_read_string(&rd)
        tx := ser_read_string(&rd)
        sp_i := ""
        for st in s.stmts { if st.speaker == sp { sp_i = st.speaker; break } }
        append(&next.history, Dialogue_Line{speaker = sp_i, text = strings.clone(tx)})
    }
    if rd.err { dialogue_runner_destroy(&next); return false }
    // re-enter at the saved statement without logging the line twice
    lines, hist := next.lines, len(next.history)
    next.pc = pc
    dialogue_run(&next)
    next.lines = lines
    for len(next.history) > hist { h := pop(&next.history); delete(h.text) }
    next.shown = f32(utf8.rune_count_in_string(next.text))
    dialogue_runner_destroy(r)
    r^ = next
    return true
}
