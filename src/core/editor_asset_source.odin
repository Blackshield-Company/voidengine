package voidengine

// The source file of an asset (E-4): is it there, inside the project, whole,
// and is it the one that was imported? The check reads the file and the files a
// glTF model names, and returns a fingerprint of all of them; editor_assets.odin
// compares it with the one the last import stored.
//
// "Whole" means what each format can prove: a .glb has its length in the header
// and valid glTF inside, a .png checksums up to its last chunk, a .jpg an end
// marker, a .wav the size of its samples, a .gltf parses and its buffers are as
// long as it says. Text and other formats have no sure end, so a file changed
// less than ED_SOURCE_SETTLE ago counts as still being written.

import "core:bytes"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import "vendor:cgltf"

ED_SOURCE_SETTLE :: time.Second
ED_SOURCE_MAX_BYTES :: 1 << 30 // all files of one asset together

Ed_Source_Problem :: enum u8 {
    None,
    Missing, // the file, or a file it names, is not there
    Broken,  // damaged, cut short, not readable, or outside the project
    Busy,    // may still be being written: ask again
}

Ed_Source_File :: struct {
    path:     string, // below the project
    size:     i64,
    modified: time.Time,
}

Ed_Source :: struct {
    problem: Ed_Source_Problem,
    message: string,
    print:   string,                    // fingerprint of all files ("" when one could not be read)
    files:   [dynamic]Ed_Source_File, // the asset's file first
    checked: time.Time,
}

ed_source_destroy :: proc(s: ^Ed_Source) {
    delete(s.message); delete(s.print)
    for f in s.files { delete(f.path) }
    delete(s.files)
    s^ = {}
}

// Checks the source file `rel` (relative to `root`). The result is the
// caller's (context.allocator).
ed_source_check :: proc(root, rel: string) -> (s: Ed_Source) {
    r := Ed_Source_Reader{src = &s}
    s.checked = time.now()
    real, err := os.get_absolute_path(root, context.temp_allocator)
    if err != nil { ed_source_fail(&s, .Broken, "the project folder cannot be opened (%v)", err); return }
    r.root = real
    if !ed_proto_rel_ok(rel) { ed_source_fail(&s, .Broken, "%q must be relative to the project, without '..'", rel); return }
    data, ok := ed_source_read(&r, rel)
    if !ok { return }
    defer delete(data)
    ext := strings.to_lower(filepath.ext(rel), context.temp_allocator)
    switch ext {
    case ".glb", ".gltf": ed_source_gltf(&r, rel, data, ext == ".glb")
    case: ed_source_content(&r, rel, ext, data)
    }
    if r.incomplete { return }
    s.print = fmt.aprintf("%016x:%d", r.hash, r.total)
    if s.problem != .None || !r.unsure { return }
    for f in s.files {
        age := time.diff(f.modified, s.checked)
        if age >= 0 && age < ED_SOURCE_SETTLE {
            ed_source_fail(&s, .Busy, "%s was changed a moment ago and may still be being written", f.path)
            break
        }
    }
    return
}

// Whether the files still look as they did when `s` was made. A file that was
// young then may have changed again within one tick of its time stamp.
ed_source_current :: proc(root: string, s: ^Ed_Source) -> bool {
    if len(s.print) == 0 || s.problem == .Busy { return false }
    for f in s.files {
        if time.diff(f.modified, s.checked) < 2 * time.Second { return false }
        st, err := os.stat(fmt.tprintf("%s/%s", root, f.path), context.temp_allocator)
        if err != nil || st.type != .Regular || st.size != f.size || st.modification_time != f.modified { return false }
    }
    return true
}

@(private="file")
Ed_Source_Reader :: struct {
    src:        ^Ed_Source,
    root:       string, // real path of the project
    hash:       u64,
    total:      i64,
    unsure:     bool, // a format without a sure end was read
    incomplete: bool, // a file could not be read: no fingerprint
}

// The first problem counts.
@(private="file")
ed_source_fail :: proc(s: ^Ed_Source, problem: Ed_Source_Problem, format: string, args: ..any) {
    if s.problem != .None { return }
    s.problem = problem
    s.message = fmt.aprintf(format, ..args)
}

@(private="file")
ed_source_read :: proc(r: ^Ed_Source_Reader, rel: string) -> (data: []u8, ok: bool) {
    defer if !ok { r.incomplete = true }
    full := fmt.tprintf("%s/%s", r.root, rel)
    st, serr := os.stat(full, context.temp_allocator)
    if serr != nil {
        if serr == .Not_Exist {
            ed_source_fail(r.src, .Missing, "%s does not exist", rel)
        } else {
            ed_source_fail(r.src, .Broken, "%s cannot be read (%v)", rel, serr)
        }
        return
    }
    // before it is opened: opening a pipe would wait for a writer
    if st.type != .Regular { ed_source_fail(r.src, .Broken, "%s is not a file", rel); return }
    real, perr := os.get_absolute_path(full, context.temp_allocator)
    if perr != nil { ed_source_fail(r.src, .Broken, "%s cannot be read (%v)", rel, perr); return }
    inside := strings.trim_right(r.root, `/\`)
    if len(real) <= len(inside) || !strings.has_prefix(real, inside) || !(real[len(inside)] == '/' || real[len(inside)] == '\\') {
        ed_source_fail(r.src, .Broken, "%s leads out of the project", rel)
        return
    }
    if r.total + st.size > ED_SOURCE_MAX_BYTES { ed_source_fail(r.src, .Broken, "%s: more than %d MiB to read", rel, ED_SOURCE_MAX_BYTES >> 20); return }
    rerr: os.Error
    data, rerr = os.read_entire_file_from_path(full, context.allocator)
    if rerr != nil { ed_source_fail(r.src, .Broken, "%s cannot be read (%v)", rel, rerr); return nil, false }
    r.hash = ser_hash(data, ser_hash(transmute([]u8)rel, r.hash ~ 0xcbf29ce484222325))
    r.total += i64(len(data))
    append(&r.src.files, Ed_Source_File{strings.clone(rel), st.size, st.modification_time})
    if len(data) == 0 { ed_source_fail(r.src, .Broken, "%s is empty", rel) }
    return data, true
}

// Checks what one file's format can prove.
@(private="file")
ed_source_content :: proc(r: ^Ed_Source_Reader, rel, ext: string, data: []u8) {
    whole := true
    switch ext {
    case ".png": whole = ed_png_whole(data)
    case ".jpg", ".jpeg": whole = ed_jpeg_whole(data)
    case ".wav": whole = ed_wav_whole(data)
    case ".obj":
        r.unsure = true
        m, ok := r3d_load_obj(string(data))
        delete(m.vertices); delete(m.indices)
        whole = ok
    case: r.unsure = true
    }
    if !whole { ed_source_fail(r.src, .Broken, "%s is damaged or cut short", rel) }
}

@(private="file")
ed_source_gltf :: proc(r: ^Ed_Source_Reader, rel: string, data: []u8, binary: bool) {
    text := string(data)
    bin: []u8
    if binary {
        ok: bool
        text, bin, ok = ed_glb_chunks(data)
        if !ok { ed_source_fail(r.src, .Broken, "%s is damaged or cut short", rel); return }
    }
    // read here first: it bounds the depth, which cgltf does not
    v, err := json_read(text, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    doc, is_obj := v.(json.Object)
    if err != nil || !is_obj { ed_source_fail(r.src, .Broken, "%s is damaged or cut short (its JSON does not parse)", rel); return }

    buffers, _ := doc["buffers"].(json.Array)
    for bv, i in buffers {
        bo, _ := bv.(json.Object)
        need, _ := bo["byteLength"].(json.Integer)
        uri, has := bo["uri"].(json.String)
        if !has {
            if i == 0 && binary && need > i64(len(bin)) { ed_source_fail(r.src, .Broken, "%s is cut short: its data has %d bytes of %d", rel, len(bin), need) }
            continue
        }
        size, ok := ed_source_dependency(r, rel, uri)
        if ok && size >= 0 && need > size { ed_source_fail(r.src, .Broken, "%s is cut short: %s has %d bytes of %d", rel, uri, size, need) }
    }
    images, _ := doc["images"].(json.Array)
    for iv in images {
        io, _ := iv.(json.Object)
        if uri, has := io["uri"].(json.String); has { ed_source_dependency(r, rel, uri) }
    }
    if r.src.problem != .None { return }

    parsed, res := cgltf.parse({}, raw_data(data), uint(len(data)))
    if res != .success { ed_source_fail(r.src, .Broken, "%s is not a valid glTF file (%v)", rel, res); return }
    defer cgltf.free(parsed)
    if res = cgltf.validate(parsed); res != .success { ed_source_fail(r.src, .Broken, "%s is not a valid glTF file (%v)", rel, res) }
}

// A file a glTF model names. size -1: the data is in the text itself.
@(private="file")
ed_source_dependency :: proc(r: ^Ed_Source_Reader, model, uri: string) -> (size: i64, ok: bool) {
    if strings.has_prefix(uri, "data:") { return -1, true }
    name := ed_uri_decode(uri)
    if len(name) == 0 || name[0] == '/' || strings.contains_any(name, ":\\") || strings.contains_rune(name, 0) {
        r.incomplete = true
        ed_source_fail(r.src, .Broken, "%s uses %q, which is not a file of the project", model, uri)
        return
    }
    dir := filepath.dir(model)
    if len(dir) == 0 { dir = "." }
    rel, _ := strings.replace_all(filepath.clean(strings.concatenate({dir, "/", name}, context.temp_allocator), context.temp_allocator) or_else "..", "\\", "/", context.temp_allocator)
    if !ed_proto_rel_ok(rel) {
        r.incomplete = true
        ed_source_fail(r.src, .Broken, "%s uses %q, which is outside the project", model, uri)
        return
    }
    for f in r.src.files { if f.path == rel { return f.size, true } }
    data := ed_source_read(r, rel) or_return
    defer delete(data)
    switch ext := strings.to_lower(filepath.ext(rel), context.temp_allocator); ext {
    case ".png", ".jpg", ".jpeg": ed_source_content(r, rel, ext, data)
    }
    return i64(len(data)), true
}

@(private="file")
ed_uri_decode :: proc(uri: string) -> string {
    out := make([dynamic]u8, 0, len(uri), context.temp_allocator)
    hex :: proc(c: u8) -> int {
        switch c {
        case '0' ..= '9': return int(c - '0')
        case 'a' ..= 'f': return int(c - 'a') + 10
        case 'A' ..= 'F': return int(c - 'A') + 10
        }
        return -1
    }
    for i := 0; i < len(uri); i += 1 {
        if uri[i] == '%' && i + 2 < len(uri) && hex(uri[i + 1]) >= 0 && hex(uri[i + 2]) >= 0 {
            append(&out, u8(hex(uri[i + 1]) * 16 + hex(uri[i + 2])))
            i += 2
        } else {
            append(&out, uri[i])
        }
    }
    return string(out[:])
}

// The JSON and the binary chunk of a .glb; not ok when it is not one or ends early.
@(private="file")
ed_glb_chunks :: proc(data: []u8) -> (text: string, bin: []u8, ok: bool) {
    if len(data) < 20 || string(data[:4]) != "glTF" { return }
    length, _ := endian.get_u32(data[8:], .Little)
    if int(length) > len(data) || length < 20 { return }
    at := 12
    for n := 0; at + 8 <= int(length); n += 1 {
        size, _ := endian.get_u32(data[at:], .Little)
        kind := string(data[at + 4:at + 8])
        if int(size) > int(length) - at - 8 { return }
        body := data[at + 8:][:size]
        if n == 0 {
            if kind != "JSON" { return }
            text = string(body)
        } else if kind == "BIN\x00" && bin == nil {
            bin = body
        }
        at += 8 + int(size)
    }
    return text, bin, true
}

@(private="file")
ed_png_whole :: proc(data: []u8) -> bool {
    if len(data) < 8 || string(data[:8]) != "\x89PNG\r\n\x1a\n" { return false }
    for at := 8; at + 12 <= len(data); {
        size, _ := endian.get_u32(data[at:], .Big)
        if int(size) > len(data) - at - 12 { return false }
        body := data[at + 4:][:4 + int(size)]
        sum, _ := endian.get_u32(data[at + 8 + int(size):], .Big)
        if hash.crc32(body) != sum { return false }
        if string(body[:4]) == "IEND" { return true }
        at += 12 + int(size)
    }
    return false
}

@(private="file")
ed_jpeg_whole :: proc(data: []u8) -> bool {
    if len(data) < 4 || data[0] != 0xff || data[1] != 0xd8 { return false }
    for at := 2; at + 2 <= len(data); {
        if data[at] != 0xff { return false }
        marker := data[at + 1]
        switch marker {
        case 0xff: at += 1; continue // fill byte
        case 0xd9: return true
        case 0x01, 0xd0 ..= 0xd7: at += 2; continue
        }
        if at + 4 > len(data) { return false }
        size, _ := endian.get_u16(data[at + 2:], .Big)
        at += 2 + int(size)
        if size < 2 || at > len(data) { return false }
        if marker != 0xda { continue }
        // picture data: up to the next marker that is neither a stuffed byte nor a restart
        for {
            next := at < len(data) ? bytes.index_byte(data[at:], 0xff) : -1
            if next < 0 || at + next + 1 >= len(data) { return false }
            at += next
            m := data[at + 1]
            if m != 0 && !(m >= 0xd0 && m <= 0xd7) { break }
            at += 2
        }
    }
    return false
}

@(private="file")
ed_wav_whole :: proc(data: []u8) -> bool {
    if len(data) < 12 || string(data[:4]) != "RIFF" || string(data[8:12]) != "WAVE" { return false }
    format := false
    for at := 12; at + 8 <= len(data); {
        size, _ := endian.get_u32(data[at:][4:], .Little)
        kind := string(data[at:][:4])
        if int(size) > len(data) - at - 8 { return false }
        if kind == "fmt " { format = true }
        if kind == "data" { return format }
        at += 8 + int(size) + int(size & 1)
    }
    return false
}

// ---- in the document server ------------------------------------------------

// The check of one source file; what was read is kept until a file changes, so
// that asking every second costs a look at the time stamps.
ed_proto_source :: proc(p: ^Ed_Proto, rel: string, fresh := false) -> ^Ed_Source {
    if s, ok := &p.sources[rel]; ok {
        if !fresh && ed_source_current(p.root, s) { return s }
        ed_source_destroy(s)
        s^ = ed_source_check(p.root, rel)
        return s
    }
    p.sources[strings.clone(rel)] = ed_source_check(p.root, rel)
    return &p.sources[rel]
}

@(private)
ed_proto_sources_clear :: proc(p: ^Ed_Proto) {
    for k, &s in p.sources { delete(k); ed_source_destroy(&s) }
    delete(p.sources)
    p.sources = nil
}
