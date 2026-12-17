package voidengine

// ============================================================================
// script: a small, sandboxed script language for runtime mods (mod.odin).
// Source is compiled to bytecode once; a Script_VM runs it with hard limits:
// an instruction budget and a memory budget per tick, a stack and call depth
// cap. Every fault (a type error, an unknown name, a budget overrun, a bad
// host call) stops only the call that hit it and is recorded on the VM with
// its line; after max_errors the VM is faulted and runs nothing more. The
// host never crashes because of a script.
//
// The language (docs/MODDING.md has the full reference):
//
//   # a comment
//   let waves = 0                     # a script global
//   fn bonus(n) { return n * 10 }     # a function
//   on wave_start(n) {                # an event handler (the game or emit() fires it)
//       waves = waves + 1
//       $score = $score + bonus(n)    # $name: a game variable (the host's)
//       if n % 5 == 0 { say("Boss wave " + str(n), 3) } elif n > 20 { say("Endless") } else { log("wave") }
//       let i = 0
//       while i < 3 { i = i + 1  if i == 2 { continue } }
//   }
//
// Values: nil, booleans, numbers (f64) and strings. Operators: + - * / %
// (+ joins strings when either side is one), == != < <= > >=, and or not.
// Host functions are bound at compile time: calling one that the host does
// not offer is a compile error, not a run-time surprise.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:time"

Script_Kind :: enum u8 { Nil, Bool, Num, Str }

Script_Value :: struct {
    kind: Script_Kind,
    b:    bool,
    n:    f64,
    s:    string,
}

script_nil :: proc "contextless" () -> Script_Value { return {} }
script_num :: proc "contextless" (n: f64) -> Script_Value { return {kind = .Num, n = n} }
script_bool :: proc "contextless" (b: bool) -> Script_Value { return {kind = .Bool, b = b} }
script_str :: proc "contextless" (s: string) -> Script_Value { return {kind = .Str, s = s} }

script_truthy :: proc "contextless" (v: Script_Value) -> bool {
    switch v.kind {
    case .Nil: return false
    case .Bool: return v.b
    case .Num: return v.n != 0
    case .Str: return len(v.s) > 0
    }
    return false
}

// The value as text (temp allocator).
script_to_string :: proc(v: Script_Value) -> string {
    switch v.kind {
    case .Nil: return "nil"
    case .Bool: return v.b ? "true" : "false"
    case .Num:
        if v.n == math.floor(v.n) && abs(v.n) < 1e15 { return fmt.tprintf("%d", i64(v.n)) }
        return fmt.tprintf("%.4g", v.n)
    case .Str: return v.s
    }
    return ""
}

// ---------------------------------------------------------------------------
// Bytecode

Script_Op :: enum u8 {
    Const, Nil, True, False, Pop,
    Get_Local, Set_Local, Get_Global, Set_Global, Get_Var, Set_Var,
    Add, Sub, Mul, Div, Mod, Neg, Not,
    Eq, Ne, Lt, Le, Gt, Ge,
    Jump, Jump_False, Jump_False_Keep, Jump_True_Keep,
    Call, Host, Ret,
}

Script_Ins :: struct {
    op:   Script_Op,
    argc: u8,  // Call / Host: the arguments
    a:    i32, // operand: constant, slot, jump target, function or host index
    line: i32,
}

Script_Fn :: struct {
    name:    string,
    arity:   int,
    locals:  int, // slots (params first)
    entry:   int, // first instruction
}

Script_Program :: struct {
    code:      [dynamic]Script_Ins,
    consts:    [dynamic]Script_Value, // strings borrow from `strings`
    fns:       [dynamic]Script_Fn,    // fns[0]: the top level (runs once at load)
    handlers:  map[string]int,        // event name -> fn
    globals:   [dynamic]string,       // names of the script globals
    vars:      [dynamic]string,       // $names used (for the host)
    host:      [dynamic]int,          // the host functions called, by api index
    strings:   [dynamic]string,       // owned text (constants, names)
    name:      string,
}

script_program_destroy :: proc(p: ^Script_Program) {
    for s in p.strings { delete(s) }
    delete(p.strings); delete(p.code); delete(p.consts); delete(p.fns)
    delete(p.handlers); delete(p.globals); delete(p.vars); delete(p.host)
    delete(p.name)
    p^ = {}
}

// ---------------------------------------------------------------------------
// The host's functions

Script_Host_Fn :: proc(vm: ^Script_VM, args: []Script_Value) -> (ret: Script_Value, err: string)
Script_Var_Get :: proc(vm: ^Script_VM, name: string) -> Script_Value
Script_Var_Set :: proc(vm: ^Script_VM, name: string, v: Script_Value) -> string // "" = ok, else the error

Script_Api :: struct {
    name:     string,
    fn:       Script_Host_Fn,
    min_args: int,
    max_args: int,
    doc:      string, // one line for the API reference
}

Script_Host :: struct {
    api:     [dynamic]Script_Api,
    get_var: Script_Var_Get,
    set_var: Script_Var_Set,
    user:    rawptr,
}

script_host_add :: proc(h: ^Script_Host, name: string, fn: Script_Host_Fn, min_args, max_args: int, doc := "") {
    for &a in h.api { if a.name == name { a = {name, fn, min_args, max_args, doc}; return } }
    append(&h.api, Script_Api{name, fn, min_args, max_args, doc})
}

script_host_find :: proc(h: ^Script_Host, name: string) -> int {
    if h == nil { return -1 }
    for a, i in h.api { if a.name == name { return i } }
    return -1
}

script_host_destroy :: proc(h: ^Script_Host) { delete(h.api); h^ = {} }

// ---------------------------------------------------------------------------
// Lexer

@(private="file")
Tok_Kind :: enum u8 {
    EOF, Ident, Var, Number, String,
    Let, Fn, On, If, Elif, Else, While, Return, Break, Continue, And, Or, Not, True, False, Nil,
    LParen, RParen, LBrace, RBrace, Comma, Semi,
    Assign, Eq, Ne, Lt, Le, Gt, Ge, Plus, Minus, Star, Slash, Percent,
    Error,
}

@(private="file")
Tok :: struct { kind: Tok_Kind, text: string, num: f64, line: i32 }

@(private="file")
keyword :: proc(w: string) -> (Tok_Kind, bool) {
    switch w {
    case "let": return .Let, true
    case "fn": return .Fn, true
    case "on": return .On, true
    case "if": return .If, true
    case "elif": return .Elif, true
    case "else": return .Else, true
    case "while": return .While, true
    case "return": return .Return, true
    case "break": return .Break, true
    case "continue": return .Continue, true
    case "and": return .And, true
    case "or": return .Or, true
    case "not": return .Not, true
    case "true": return .True, true
    case "false": return .False, true
    case "nil": return .Nil, true
    }
    return .Ident, false
}

@(private="file")
lex :: proc(src: string, toks: ^[dynamic]Tok) -> (err: string, err_line: i32) {
    i := 0
    line := i32(1)
    is_id :: proc(c: u8) -> bool { return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') }
    for i < len(src) {
        c := src[i]
        switch {
        case c == '\n': line += 1; i += 1
        case c == ' ' || c == '\t' || c == '\r': i += 1
        case c == '#':
            for i < len(src) && src[i] != '\n' { i += 1 }
        case c >= '0' && c <= '9':
            j := i
            for j < len(src) && ((src[j] >= '0' && src[j] <= '9') || src[j] == '.') { j += 1 }
            v, ok := strconv.parse_f64(src[i:j])
            if !ok { return fmt.tprintf("bad number %q", src[i:j]), line }
            append(toks, Tok{.Number, src[i:j], v, line})
            i = j
        case c == '"':
            j := i + 1
            sb := strings.builder_make(context.temp_allocator)
            closed := false
            for j < len(src) {
                d := src[j]
                if d == '"' { closed = true; j += 1; break }
                if d == '\n' { break }
                if d == '\\' && j + 1 < len(src) {
                    switch src[j + 1] {
                    case 'n': strings.write_byte(&sb, '\n')
                    case 't': strings.write_byte(&sb, '\t')
                    case '"': strings.write_byte(&sb, '"')
                    case '\\': strings.write_byte(&sb, '\\')
                    case: return fmt.tprintf("unknown escape \\%c", rune(src[j + 1])), line
                    }
                    j += 2
                    continue
                }
                strings.write_byte(&sb, d)
                j += 1
            }
            if !closed { return "unterminated string", line }
            append(toks, Tok{.String, strings.to_string(sb), 0, line})
            i = j
        case is_id(c) || c == '$':
            j := i + 1
            for j < len(src) && is_id(src[j]) { j += 1 }
            word := src[i:j]
            if c == '$' {
                if len(word) < 2 { return "$ needs a name", line }
                append(toks, Tok{.Var, word[1:], 0, line})
            } else if k, ok := keyword(word); ok {
                append(toks, Tok{k, word, 0, line})
            } else {
                append(toks, Tok{.Ident, word, 0, line})
            }
            i = j
        case:
            two := i + 1 < len(src) ? src[i:i + 2] : ""
            k := Tok_Kind.Error
            n := 1
            switch two {
            case "==": k, n = .Eq, 2
            case "!=": k, n = .Ne, 2
            case "<=": k, n = .Le, 2
            case ">=": k, n = .Ge, 2
            }
            if n == 1 {
                switch c {
                case '(': k = .LParen
                case ')': k = .RParen
                case '{': k = .LBrace
                case '}': k = .RBrace
                case ',': k = .Comma
                case ';': k = .Semi
                case '=': k = .Assign
                case '<': k = .Lt
                case '>': k = .Gt
                case '+': k = .Plus
                case '-': k = .Minus
                case '*': k = .Star
                case '/': k = .Slash
                case '%': k = .Percent
                }
            }
            if k == .Error { return fmt.tprintf("unexpected character %q", src[i:i + 1]), line }
            append(toks, Tok{k, src[i:i + n], 0, line})
            i += n
        }
    }
    append(toks, Tok{.EOF, "", 0, line})
    return "", 0
}

// ---------------------------------------------------------------------------
// Compiler (single pass over the tokens, Pratt expressions)

@(private="file")
Loop :: struct { start: int, breaks: [dynamic]int }

@(private="file")
Compiler :: struct {
    toks:    []Tok,
    pos:     int,
    prog:    ^Script_Program,
    host:    ^Script_Host,
    fn:      int,
    scopes:  [dynamic]string, // the locals' names in slot order (shadowing: latest wins)
    scope_marks: [dynamic]int,
    loops:   [dynamic]Loop,
    err:     string,
    err_line: i32,
    fn_names: map[string]int,
}

@(private="file")
peek :: proc(c: ^Compiler) -> Tok { return c.toks[c.pos] }

@(private="file")
next :: proc(c: ^Compiler) -> Tok {
    t := c.toks[c.pos]
    if c.pos < len(c.toks) - 1 { c.pos += 1 }
    return t
}

@(private="file")
fail :: proc(c: ^Compiler, msg: string, line: i32 = -1) {
    if c.err != "" { return }
    c.err = msg
    c.err_line = line >= 0 ? line : peek(c).line
}

@(private="file")
expect :: proc(c: ^Compiler, k: Tok_Kind, what: string) -> Tok {
    t := peek(c)
    if t.kind != k { fail(c, fmt.tprintf("expected %s, found %q", what, t.kind == .EOF ? "end of file" : t.text)); return t }
    return next(c)
}

@(private="file")
emit :: proc(c: ^Compiler, op: Script_Op, a: i32 = 0, argc: u8 = 0, line: i32 = -1) -> int {
    l := line >= 0 ? line : c.toks[max(c.pos - 1, 0)].line
    append(&c.prog.code, Script_Ins{op = op, a = a, argc = argc, line = l})
    return len(c.prog.code) - 1
}

@(private="file")
own :: proc(c: ^Compiler, s: string) -> string {
    for x in c.prog.strings { if x == s { return x } }
    o := strings.clone(s)
    append(&c.prog.strings, o)
    return o
}

@(private="file")
const_index :: proc(c: ^Compiler, v: Script_Value) -> i32 {
    for k, i in c.prog.consts { if k.kind == v.kind && k.n == v.n && k.s == v.s && k.b == v.b { return i32(i) } }
    vv := v
    if v.kind == .Str { vv.s = own(c, v.s) }
    append(&c.prog.consts, vv)
    return i32(len(c.prog.consts) - 1)
}

@(private="file")
local_find :: proc(c: ^Compiler, name: string) -> int {
    for i := len(c.scopes) - 1; i >= 0; i -= 1 { if c.scopes[i] == name { return i } }
    return -1
}

@(private="file")
global_find :: proc(c: ^Compiler, name: string) -> int {
    for g, i in c.prog.globals { if g == name { return i } }
    return -1
}

@(private="file")
var_index :: proc(c: ^Compiler, name: string) -> i32 {
    for v, i in c.prog.vars { if v == name { return i32(i) } }
    append(&c.prog.vars, own(c, name))
    return i32(len(c.prog.vars) - 1)
}

@(private="file")
SCRIPT_MAX_LOCALS :: 200

@(private="file")
declare_local :: proc(c: ^Compiler, name: string) -> int {
    append(&c.scopes, name)
    f := &c.prog.fns[c.fn]
    f.locals = max(f.locals, len(c.scopes))
    if len(c.scopes) > SCRIPT_MAX_LOCALS { fail(c, "too many local names in one function") }
    return len(c.scopes) - 1
}

@(private="file")
Prec :: enum u8 { None, Or, And, Not, Compare, Term, Factor, Unary, Call }

@(private="file")
binary_prec :: proc(k: Tok_Kind) -> Prec {
    #partial switch k {
    case .Or: return .Or
    case .And: return .And
    case .Eq, .Ne, .Lt, .Le, .Gt, .Ge: return .Compare
    case .Plus, .Minus: return .Term
    case .Star, .Slash, .Percent: return .Factor
    }
    return .None
}

@(private="file")
expression :: proc(c: ^Compiler, min: Prec = .Or) {
    if c.err != "" { return }
    t := next(c)
    #partial switch t.kind {
    case .Number: emit(c, .Const, const_index(c, script_num(t.num)), line = t.line)
    case .String: emit(c, .Const, const_index(c, script_str(t.text)), line = t.line)
    case .True: emit(c, .True, line = t.line)
    case .False: emit(c, .False, line = t.line)
    case .Nil: emit(c, .Nil, line = t.line)
    case .Var: emit(c, .Get_Var, var_index(c, t.text), line = t.line)
    case .LParen:
        expression(c)
        expect(c, .RParen, "')'")
    case .Minus:
        expression(c, .Unary)
        emit(c, .Neg, line = t.line)
    case .Not:
        expression(c, .Not)
        emit(c, .Not, line = t.line)
    case .Ident:
        if peek(c).kind == .LParen {
            call(c, t)
        } else if l := local_find(c, t.text); l >= 0 {
            emit(c, .Get_Local, i32(l), line = t.line)
        } else if g := global_find(c, t.text); g >= 0 {
            emit(c, .Get_Global, i32(g), line = t.line)
        } else {
            fail(c, fmt.tprintf("unknown name %q", t.text), t.line)
        }
    case:
        fail(c, fmt.tprintf("expected a value, found %q", t.kind == .EOF ? "end of file" : t.text), t.line)
        return
    }
    for c.err == "" {
        op := peek(c)
        p := binary_prec(op.kind)
        if p == .None || p < min { break }
        next(c)
        #partial switch op.kind {
        case .And:
            j := emit(c, .Jump_False_Keep, line = op.line)
            emit(c, .Pop)
            expression(c, Prec(u8(p) + 1))
            c.prog.code[j].a = i32(len(c.prog.code))
        case .Or:
            j := emit(c, .Jump_True_Keep, line = op.line)
            emit(c, .Pop)
            expression(c, Prec(u8(p) + 1))
            c.prog.code[j].a = i32(len(c.prog.code))
        case:
            expression(c, Prec(u8(p) + 1))
            o: Script_Op
            #partial switch op.kind {
            case .Plus: o = .Add
            case .Minus: o = .Sub
            case .Star: o = .Mul
            case .Slash: o = .Div
            case .Percent: o = .Mod
            case .Eq: o = .Eq
            case .Ne: o = .Ne
            case .Lt: o = .Lt
            case .Le: o = .Le
            case .Gt: o = .Gt
            case .Ge: o = .Ge
            }
            emit(c, o, line = op.line)
        }
    }
}

@(private="file")
call :: proc(c: ^Compiler, name: Tok) {
    next(c) // (
    argc := 0
    if peek(c).kind != .RParen {
        for c.err == "" {
            expression(c)
            argc += 1
            if peek(c).kind != .Comma { break }
            next(c)
        }
    }
    expect(c, .RParen, "')' after the arguments")
    if argc > 16 { fail(c, "at most 16 arguments", name.line); return }
    if fi, ok := c.fn_names[name.text]; ok {
        if c.prog.fns[fi].arity != argc && c.prog.fns[fi].arity >= 0 {
            fail(c, fmt.tprintf("%s takes %d arguments, given %d", name.text, c.prog.fns[fi].arity, argc), name.line)
        }
        emit(c, .Call, i32(fi), u8(argc), name.line)
        return
    }
    hi := script_host_find(c.host, name.text)
    if hi < 0 { fail(c, fmt.tprintf("unknown function %q", name.text), name.line); return }
    a := c.host.api[hi]
    if argc < a.min_args || argc > a.max_args {
        fail(c, fmt.tprintf("%s takes %d to %d arguments, given %d", name.text, a.min_args, a.max_args, argc), name.line)
    }
    found := false
    for h in c.prog.host { if h == hi { found = true } }
    if !found { append(&c.prog.host, hi) }
    emit(c, .Host, i32(hi), u8(argc), name.line)
}

@(private="file")
block :: proc(c: ^Compiler) {
    expect(c, .LBrace, "'{'")
    append(&c.scope_marks, len(c.scopes))
    for c.err == "" && peek(c).kind != .RBrace && peek(c).kind != .EOF { statement(c) }
    expect(c, .RBrace, "'}'")
    resize(&c.scopes, pop(&c.scope_marks))
}

@(private="file")
statement :: proc(c: ^Compiler) {
    if c.err != "" { return }
    t := peek(c)
    #partial switch t.kind {
    case .Semi: next(c)
    case .Let:
        next(c)
        name := expect(c, .Ident, "a name after let")
        if peek(c).kind == .Assign { next(c); expression(c) } else { emit(c, .Nil) }
        if c.fn == 0 && len(c.scope_marks) == 0 {
            g := global_find(c, name.text)
            if g < 0 { append(&c.prog.globals, own(c, name.text)); g = len(c.prog.globals) - 1 }
            emit(c, .Set_Global, i32(g), line = name.line)
        } else {
            l := declare_local(c, name.text)
            emit(c, .Set_Local, i32(l), line = name.line)
        }
    case .If:
        next(c)
        ends := make([dynamic]int, context.temp_allocator)
        expression(c)
        jf := emit(c, .Jump_False)
        block(c)
        for c.err == "" {
            if peek(c).kind == .Elif {
                append(&ends, emit(c, .Jump))
                c.prog.code[jf].a = i32(len(c.prog.code))
                next(c)
                expression(c)
                jf = emit(c, .Jump_False)
                block(c)
                continue
            }
            if peek(c).kind == .Else {
                append(&ends, emit(c, .Jump))
                c.prog.code[jf].a = i32(len(c.prog.code))
                jf = -1
                next(c)
                block(c)
            }
            break
        }
        if jf >= 0 { c.prog.code[jf].a = i32(len(c.prog.code)) }
        for e in ends { c.prog.code[e].a = i32(len(c.prog.code)) }
    case .While:
        next(c)
        start := len(c.prog.code)
        expression(c)
        jf := emit(c, .Jump_False)
        append(&c.loops, Loop{start = start, breaks = make([dynamic]int, context.temp_allocator)})
        block(c)
        emit(c, .Jump, i32(start))
        lp := pop(&c.loops)
        c.prog.code[jf].a = i32(len(c.prog.code))
        for b in lp.breaks { c.prog.code[b].a = i32(len(c.prog.code)) }
    case .Break, .Continue:
        next(c)
        if len(c.loops) == 0 { fail(c, fmt.tprintf("%s outside a loop", t.text), t.line); return }
        lp := &c.loops[len(c.loops) - 1]
        if t.kind == .Break { append(&lp.breaks, emit(c, .Jump)) } else { emit(c, .Jump, i32(lp.start)) }
    case .Return:
        next(c)
        if c.fn == 0 { fail(c, "return outside a function", t.line); return }
        k := peek(c).kind
        if k == .RBrace || k == .Semi || k == .EOF || peek(c).line != t.line { emit(c, .Nil) } else { expression(c) }
        emit(c, .Ret)
    case .Ident:
        if c.pos + 1 < len(c.toks) && c.toks[c.pos + 1].kind == .Assign {
            next(c); next(c)
            expression(c)
            if l := local_find(c, t.text); l >= 0 {
                emit(c, .Set_Local, i32(l), line = t.line)
            } else if g := global_find(c, t.text); g >= 0 {
                emit(c, .Set_Global, i32(g), line = t.line)
            } else {
                fail(c, fmt.tprintf("unknown name %q (declare it with let)", t.text), t.line)
            }
            return
        }
        expression(c)
        emit(c, .Pop)
    case .Var:
        if c.pos + 1 < len(c.toks) && c.toks[c.pos + 1].kind == .Assign {
            next(c); next(c)
            expression(c)
            emit(c, .Set_Var, var_index(c, t.text), line = t.line)
            return
        }
        expression(c)
        emit(c, .Pop)
    case .Fn, .On:
        fail(c, fmt.tprintf("%s only at the top level", t.text), t.line)
    case:
        expression(c)
        emit(c, .Pop)
    }
}

@(private="file")
function :: proc(c: ^Compiler, handler: bool) {
    kw := next(c)
    name := expect(c, .Ident, handler ? "an event name after on" : "a function name after fn")
    if c.err != "" { return }
    fi: int
    if handler {
        if _, dup := c.prog.handlers[name.text]; dup { fail(c, fmt.tprintf("a second handler for %q", name.text), name.line); return }
        append(&c.prog.fns, Script_Fn{name = own(c, name.text), arity = -1})
        fi = len(c.prog.fns) - 1
        c.prog.handlers[own(c, name.text)] = fi
    } else {
        fi = c.fn_names[name.text]
    }
    // the function body sits after a jump that the top level takes over it
    skip := emit(c, .Jump, line = kw.line)
    saved_fn := c.fn
    saved_scopes := c.scopes
    saved_marks := c.scope_marks
    c.scopes = make([dynamic]string, context.temp_allocator)
    c.scope_marks = make([dynamic]int, context.temp_allocator)
    c.fn = fi
    c.prog.fns[fi].entry = len(c.prog.code)
    expect(c, .LParen, "'('")
    n := 0
    if peek(c).kind != .RParen {
        for c.err == "" {
            p := expect(c, .Ident, "a parameter name")
            declare_local(c, p.text)
            n += 1
            if peek(c).kind != .Comma { break }
            next(c)
        }
    }
    expect(c, .RParen, "')'")
    if handler { c.prog.fns[fi].arity = n } else if c.prog.fns[fi].arity != n { fail(c, "parameter count changed", name.line) }
    block(c)
    emit(c, .Nil)
    emit(c, .Ret)
    c.fn = saved_fn
    c.scopes = saved_scopes
    c.scope_marks = saved_marks
    c.prog.code[skip].a = i32(len(c.prog.code))
}

// Compiles source. On a compile error the program is empty and err is
// "name:line: message" (temp allocator).
script_compile :: proc(src: string, name: string, host: ^Script_Host) -> (prog: Script_Program, err: string) {
    toks := make([dynamic]Tok, context.temp_allocator)
    if e, line := lex(src, &toks); e != "" {
        return {}, fmt.tprintf("%s:%d: %s", name, line, e)
    }
    prog.name = strings.clone(name)
    c := Compiler{toks = toks[:], prog = &prog, host = host}
    c.fn_names = make(map[string]int, 16, context.temp_allocator)
    c.scopes = make([dynamic]string, context.temp_allocator)
    c.scope_marks = make([dynamic]int, context.temp_allocator)
    c.loops = make([dynamic]Loop, context.temp_allocator)
    append(&prog.fns, Script_Fn{name = own(&c, "<top>"), arity = 0})
    // functions first (so calls may come before the definition), with their arity
    for i := 0; i + 1 < len(toks); i += 1 {
        if toks[i].kind != .Fn || toks[i + 1].kind != .Ident { continue }
        n := toks[i + 1].text
        if _, dup := c.fn_names[n]; dup { return fail_prog(&prog, name, toks[i + 1].line, fmt.tprintf("a second function %q", n)) }
        if script_host_find(host, n) >= 0 { return fail_prog(&prog, name, toks[i + 1].line, fmt.tprintf("%q is a host function", n)) }
        arity := 0
        j := i + 3
        if j < len(toks) && toks[j].kind != .RParen {
            arity = 1
            for j < len(toks) && toks[j].kind != .RParen && toks[j].kind != .EOF { if toks[j].kind == .Comma { arity += 1 }; j += 1 }
        }
        append(&prog.fns, Script_Fn{name = own(&c, n), arity = arity})
        c.fn_names[n] = len(prog.fns) - 1
    }
    for c.err == "" && peek(&c).kind != .EOF {
        k := peek(&c).kind
        if k == .Fn || k == .On { function(&c, k == .On) } else { statement(&c) }
    }
    emit(&c, .Nil)
    emit(&c, .Ret)
    if c.err != "" { return fail_prog(&prog, name, c.err_line, c.err) }
    return prog, ""
}

@(private="file")
fail_prog :: proc(p: ^Script_Program, name: string, line: i32, msg: string) -> (Script_Program, string) {
    e := fmt.tprintf("%s:%d: %s", name, line, msg)
    script_program_destroy(p)
    return {}, e
}

// ---------------------------------------------------------------------------
// The VM

SCRIPT_STACK  :: 256
SCRIPT_FRAMES :: 48

Script_Limits :: struct {
    instructions: int, // per tick (script_tick_begin)
    memory:       int, // bytes of strings made per tick, and held in globals at once
    max_errors:   int, // then the VM is faulted
    string_max:   int, // longest string a script may make
}

script_limits_default :: proc() -> Script_Limits {
    return {instructions = 20000, memory = 64 * 1024, max_errors = 8, string_max = 4096}
}

@(private="file")
Frame :: struct { fn: int, ip: int, base: int }

Script_Stats :: struct {
    instructions:      u64, // all time
    tick_instructions: int, // this tick
    peak_tick:         int, // most in one tick
    calls:             int, // handler calls
    stopped:           int, // calls stopped by a limit
    errors:            int,
}

Script_VM :: struct {
    prog:    Script_Program,
    host:    ^Script_Host,
    limits:  Script_Limits,
    globals: [dynamic]Script_Value,
    global_bytes: int,        // string bytes held by globals
    stack:   [SCRIPT_STACK]Script_Value,
    sp:      int,
    frames:  [SCRIPT_FRAMES]Frame,
    fp:      int,
    budget:  int,  // instructions left this tick
    mem_tick: int, // string bytes made this tick
    rng:     Rng,
    faulted: bool,
    errors:  [dynamic]string, // the last max_errors messages (owned)
    stats:   Script_Stats,
    user:    rawptr, // the host's (mod runtime) state
    owner:   int,    // the host's tag (the mod index)
}

// Compiles and loads a script, then runs its top level (one tick's budget).
script_vm_init :: proc(vm: ^Script_VM, src, name: string, host: ^Script_Host, limits := Script_Limits{}, seed: u64 = 1) -> (err: string) {
    vm.host = host
    vm.limits = limits.instructions > 0 ? limits : script_limits_default()
    vm.rng = rng_make(seed)
    prog, e := script_compile(src, name, host)
    if e != "" { return e }
    vm.prog = prog
    resize(&vm.globals, len(prog.globals))
    script_tick_begin(vm)
    if _, rerr := script_run(vm, 0, nil); rerr != "" { return rerr }
    return ""
}

script_vm_destroy :: proc(vm: ^Script_VM) {
    for g in vm.globals { if g.kind == .Str { delete(g.s) } }
    delete(vm.globals)
    for e in vm.errors { delete(e) }
    delete(vm.errors)
    script_program_destroy(&vm.prog)
    vm^ = {}
}

// A new tick: the instruction and memory budgets refill.
script_tick_begin :: proc(vm: ^Script_VM) {
    vm.budget = vm.limits.instructions
    vm.mem_tick = 0
    vm.stats.tick_instructions = 0
}

script_has_handler :: proc(vm: ^Script_VM, event: string) -> bool {
    _, ok := vm.prog.handlers[event]
    return ok
}

@(private="file")
vm_error :: proc(vm: ^Script_VM, line: i32, msg: string) -> string {
    e := fmt.aprintf("%s:%d: %s", vm.prog.name, line, msg)
    vm.stats.errors += 1
    append(&vm.errors, e)
    if len(vm.errors) > max(vm.limits.max_errors, 1) { delete(vm.errors[0]); ordered_remove(&vm.errors, 0) }
    if vm.stats.errors >= vm.limits.max_errors { vm.faulted = true }
    vm.sp, vm.fp = 0, 0
    return e
}

// Calls an event handler (missing handler: nothing, no error). Arguments
// beyond the handler's parameters are dropped, missing ones are nil.
// Returns the error ("" = ok; temp allocator copy).
script_fire :: proc(vm: ^Script_VM, event: string, args: ..Script_Value) -> string {
    if vm.faulted { return "" }
    fi, ok := vm.prog.handlers[event]
    if !ok { return "" }
    vm.stats.calls += 1
    _, err := script_run(vm, fi, args)
    return err
}

// Calls a script function by name.
script_call :: proc(vm: ^Script_VM, name: string, args: ..Script_Value) -> (ret: Script_Value, err: string) {
    if vm.faulted { return {}, "faulted" }
    for f, i in vm.prog.fns {
        if i > 0 && f.name == name { return script_run(vm, i, args) }
    }
    return {}, fmt.tprintf("no function %q", name)
}

@(private="file")
str_value :: proc(vm: ^Script_VM, s: string, line: i32) -> (v: Script_Value, err: string) {
    if len(s) > vm.limits.string_max { return {}, fmt.tprintf("string longer than %d bytes", vm.limits.string_max) }
    vm.mem_tick += len(s)
    if vm.mem_tick > vm.limits.memory { return {}, fmt.tprintf("memory budget (%d bytes a tick) exceeded", vm.limits.memory) }
    return script_str(s), ""
}

// Runs function fi to its return, under the budgets.
script_run :: proc(vm: ^Script_VM, fi: int, args: []Script_Value) -> (ret: Script_Value, err: string) {
    return vm_run(vm, fi, args, true)
}

// The dispatch loop; check = false skips the instruction budget (only for
// measuring what the check costs: never in a game).
vm_run :: proc(vm: ^Script_VM, fi: int, args: []Script_Value, $CHECK: bool) -> (ret: Script_Value, err: string) {
    p := &vm.prog
    f := p.fns[fi]
    if vm.fp >= SCRIPT_FRAMES - 1 { return {}, vm_error(vm, 0, "calls nested too deep") }
    entry_fp := vm.fp
    base := vm.sp
    nl := max(f.locals, 0)
    if base + nl + 8 > SCRIPT_STACK { return {}, vm_error(vm, 0, "stack full") }
    for i in 0 ..< nl { vm.stack[base + i] = i < len(args) && i < max(f.arity, 0) ? args[i] : {} }
    if f.arity < 0 { for i in 0 ..< min(len(args), nl) { vm.stack[base + i] = args[i] } }
    vm.sp = base + nl
    vm.frames[vm.fp] = {fn = fi, ip = f.entry, base = base}
    vm.fp += 1
    used := 0
    defer {
        vm.stats.instructions += u64(used)
        vm.stats.tick_instructions += used
        vm.stats.peak_tick = max(vm.stats.peak_tick, vm.stats.tick_instructions)
    }
    fr := &vm.frames[vm.fp - 1]
    code := p.code[:]
    for {
        when CHECK {
            if vm.budget <= 0 {
                vm.stats.stopped += 1
                return {}, vm_error(vm, code[fr.ip].line, fmt.tprintf("instruction budget (%d a tick) exceeded: stopped", vm.limits.instructions))
            }
            vm.budget -= 1
        }
        used += 1
        ins := code[fr.ip]
        fr.ip += 1
        if vm.sp >= SCRIPT_STACK - 2 { return {}, vm_error(vm, ins.line, "stack full") }
        switch ins.op {
        case .Const: vm.stack[vm.sp] = p.consts[ins.a]; vm.sp += 1
        case .Nil: vm.stack[vm.sp] = {}; vm.sp += 1
        case .True: vm.stack[vm.sp] = script_bool(true); vm.sp += 1
        case .False: vm.stack[vm.sp] = script_bool(false); vm.sp += 1
        case .Pop: vm.sp -= 1
        case .Get_Local: vm.stack[vm.sp] = vm.stack[fr.base + int(ins.a)]; vm.sp += 1
        case .Set_Local: vm.sp -= 1; vm.stack[fr.base + int(ins.a)] = vm.stack[vm.sp]
        case .Get_Global: vm.stack[vm.sp] = vm.globals[ins.a]; vm.sp += 1
        case .Set_Global:
            vm.sp -= 1
            v := vm.stack[vm.sp]
            old := &vm.globals[ins.a]
            // Get_Global borrows the owned string: self-assignment must not
            // free it before a clone would read it. Equal values need no write.
            if old.kind == .Str && v.kind == .Str && old.s == v.s { continue }
            if old.kind == .Str { vm.global_bytes -= len(old.s); delete(old.s) }
            if v.kind == .Str {
                if vm.global_bytes + len(v.s) > vm.limits.memory { old^ = {}; return {}, vm_error(vm, ins.line, "memory budget exceeded by globals") }
                v.s = strings.clone(v.s)
                vm.global_bytes += len(v.s)
            }
            old^ = v
        case .Get_Var:
            v: Script_Value
            if vm.host != nil && vm.host.get_var != nil { v = vm.host.get_var(vm, p.vars[ins.a]) }
            vm.stack[vm.sp] = v; vm.sp += 1
        case .Set_Var:
            vm.sp -= 1
            if vm.host == nil || vm.host.set_var == nil { return {}, vm_error(vm, ins.line, "no game variables here") }
            if e := vm.host.set_var(vm, p.vars[ins.a], vm.stack[vm.sp]); e != "" { return {}, vm_error(vm, ins.line, e) }
        case .Add, .Sub, .Mul, .Div, .Mod, .Lt, .Le, .Gt, .Ge:
            vm.sp -= 1
            b := vm.stack[vm.sp]
            a := &vm.stack[vm.sp - 1]
            if ins.op == .Add && (a.kind == .Str || b.kind == .Str) {
                s := strings.concatenate({script_to_string(a^), script_to_string(b)}, context.temp_allocator)
                v, e := str_value(vm, s, ins.line)
                if e != "" { return {}, vm_error(vm, ins.line, e) }
                a^ = v
                continue
            }
            if (ins.op == .Lt || ins.op == .Le || ins.op == .Gt || ins.op == .Ge) && a.kind == .Str && b.kind == .Str {
                r: bool
                #partial switch ins.op {
                case .Lt: r = a.s < b.s
                case .Le: r = a.s <= b.s
                case .Gt: r = a.s > b.s
                case .Ge: r = a.s >= b.s
                }
                a^ = script_bool(r)
                continue
            }
            if a.kind != .Num || b.kind != .Num {
                return {}, vm_error(vm, ins.line, fmt.tprintf("%v needs numbers, got %v and %v", ins.op, a.kind, b.kind))
            }
            x, y := a.n, b.n
            #partial switch ins.op {
            case .Add: a^ = script_num(x + y)
            case .Sub: a^ = script_num(x - y)
            case .Mul: a^ = script_num(x * y)
            case .Div:
                if y == 0 { return {}, vm_error(vm, ins.line, "division by zero") }
                a^ = script_num(x / y)
            case .Mod:
                if y == 0 { return {}, vm_error(vm, ins.line, "modulo by zero") }
                a^ = script_num(x - math.floor(x / y) * y)
            case .Lt: a^ = script_bool(x < y)
            case .Le: a^ = script_bool(x <= y)
            case .Gt: a^ = script_bool(x > y)
            case .Ge: a^ = script_bool(x >= y)
            }
        case .Eq, .Ne:
            vm.sp -= 1
            b := vm.stack[vm.sp]
            a := &vm.stack[vm.sp - 1]
            eq := a.kind == b.kind
            if eq {
                switch a.kind {
                case .Nil:
                case .Bool: eq = a.b == b.b
                case .Num: eq = a.n == b.n
                case .Str: eq = a.s == b.s
                }
            }
            a^ = script_bool(ins.op == .Eq ? eq : !eq)
        case .Neg:
            a := &vm.stack[vm.sp - 1]
            if a.kind != .Num { return {}, vm_error(vm, ins.line, fmt.tprintf("cannot negate %v", a.kind)) }
            a.n = -a.n
        case .Not:
            a := &vm.stack[vm.sp - 1]
            a^ = script_bool(!script_truthy(a^))
        case .Jump: fr.ip = int(ins.a)
        case .Jump_False:
            vm.sp -= 1
            if !script_truthy(vm.stack[vm.sp]) { fr.ip = int(ins.a) }
        case .Jump_False_Keep: if !script_truthy(vm.stack[vm.sp - 1]) { fr.ip = int(ins.a) }
        case .Jump_True_Keep: if script_truthy(vm.stack[vm.sp - 1]) { fr.ip = int(ins.a) }
        case .Call:
            cf := p.fns[ins.a]
            if vm.fp >= SCRIPT_FRAMES { return {}, vm_error(vm, ins.line, "calls nested too deep") }
            argc := int(ins.argc)
            nb := vm.sp - argc
            n2 := max(cf.locals, argc)
            if nb + n2 + 8 > SCRIPT_STACK { return {}, vm_error(vm, ins.line, "stack full") }
            for i in argc ..< n2 { vm.stack[nb + i] = {} }
            vm.sp = nb + n2
            vm.frames[vm.fp] = {fn = int(ins.a), ip = cf.entry, base = nb}
            vm.fp += 1
            fr = &vm.frames[vm.fp - 1]
        case .Host:
            api := vm.host.api[ins.a]
            argc := int(ins.argc)
            args := vm.stack[vm.sp - argc:vm.sp]
            r, e := api.fn(vm, args)
            if e != "" { return {}, vm_error(vm, ins.line, fmt.tprintf("%s: %s", api.name, e)) }
            if r.kind == .Str {
                v, e2 := str_value(vm, r.s, ins.line)
                if e2 != "" { return {}, vm_error(vm, ins.line, e2) }
                r = v
            }
            vm.sp -= argc
            vm.stack[vm.sp] = r
            vm.sp += 1
            if vm.faulted { return {}, "faulted" }
        case .Ret:
            r := vm.stack[vm.sp - 1]
            vm.sp = fr.base
            vm.fp -= 1
            if vm.fp == entry_fp { return r, "" }
            fr = &vm.frames[vm.fp - 1]
            vm.stack[vm.sp] = r
            vm.sp += 1
        }
    }
}

// ---------------------------------------------------------------------------
// The standard functions every host offers (script_host_std): pure, no I/O.

script_host_std :: proc(h: ^Script_Host) {
    script_host_add(h, "abs", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        if a[0].kind != .Num { return {}, "needs a number" }
        return script_num(abs(a[0].n)), ""
    }, 1, 1, "abs(x): |x|")
    script_host_add(h, "floor", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        if a[0].kind != .Num { return {}, "needs a number" }
        return script_num(math.floor(a[0].n)), ""
    }, 1, 1, "floor(x): x rounded down")
    script_host_add(h, "sqrt", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        if a[0].kind != .Num || a[0].n < 0 { return {}, "needs a number >= 0" }
        return script_num(math.sqrt(a[0].n)), ""
    }, 1, 1, "sqrt(x): the square root")
    script_host_add(h, "min", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        if a[0].kind != .Num || a[1].kind != .Num { return {}, "needs numbers" }
        return script_num(min(a[0].n, a[1].n)), ""
    }, 2, 2, "min(a, b)")
    script_host_add(h, "max", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        if a[0].kind != .Num || a[1].kind != .Num { return {}, "needs numbers" }
        return script_num(max(a[0].n, a[1].n)), ""
    }, 2, 2, "max(a, b)")
    script_host_add(h, "clamp", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        if a[0].kind != .Num || a[1].kind != .Num || a[2].kind != .Num { return {}, "needs numbers" }
        return script_num(min(max(a[0].n, a[1].n), a[2].n)), ""
    }, 3, 3, "clamp(x, lo, hi)")
    script_host_add(h, "str", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        return script_str(script_to_string(a[0])), ""
    }, 1, 1, "str(x): x as text")
    script_host_add(h, "num", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        #partial switch a[0].kind {
        case .Num: return a[0], ""
        case .Bool: return script_num(a[0].b ? 1 : 0), ""
        case .Str:
            v, ok := strconv.parse_f64(a[0].s)
            return ok ? script_num(v) : {}, ""
        }
        return {}, ""
    }, 1, 1, "num(x): x as a number (nil when it is not one)")
    script_host_add(h, "len", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        if a[0].kind != .Str { return {}, "needs a string" }
        return script_num(f64(len(a[0].s))), ""
    }, 1, 1, "len(s): the length of a string in bytes")
    script_host_add(h, "rand", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        if a[0].kind != .Num || a[1].kind != .Num { return {}, "needs numbers" }
        return script_num(a[0].n + f64(rng_f32(&vm.rng)) * (a[1].n - a[0].n)), ""
    }, 2, 2, "rand(lo, hi): a number in [lo, hi) from the script's own seeded generator")
    script_host_add(h, "randi", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        if a[0].kind != .Num || a[1].kind != .Num || a[1].n < a[0].n { return {}, "needs lo <= hi" }
        return script_num(f64(rng_range_i(&vm.rng, int(a[0].n), int(a[1].n)))), ""
    }, 2, 2, "randi(lo, hi): a whole number in [lo, hi]")
}

// Measures the instruction budget check: runs fn (by name) n times with and
// without the check and returns the nanoseconds per instruction of each.
script_bench_check :: proc(vm: ^Script_VM, name: string, n: int) -> (with_ns, without_ns: f64, instructions: u64) {
    fi := -1
    for f, i in vm.prog.fns { if f.name == name { fi = i } }
    if fi < 0 { return }
    limits := vm.limits
    vm.limits.instructions = max(int)
    defer vm.limits = limits
    i0 := vm.stats.instructions
    t0 := time.tick_now()
    for _ in 0 ..< n { vm.budget = max(int); vm_run(vm, fi, nil, true) }
    t1 := time.tick_now()
    instructions = vm.stats.instructions - i0
    for _ in 0 ..< n { vm_run(vm, fi, nil, false) }
    t2 := time.tick_now()
    per := f64(max(instructions, 1))
    return f64(time.tick_diff(t0, t1)) / per, f64(time.tick_diff(t1, t2)) / per, instructions
}
