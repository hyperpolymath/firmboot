#!/usr/bin/env julia
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
#
# spdx-coverage.jl — licence and copyright coverage check for this repository.
#
# Replaces `reuse lint` (the REUSE tool is implemented in Python, which is
# banned estate-wide). Tooling only: this is not an FFI or an ABI layer (FFIs
# stay pure Zig, ABIs stay pure Idris2). Standard library only.
#
# A file is covered when it has BOTH a licence and a copyright notice from:
#   * in-file licence-identifier and file-copyright-text tags;
#   * a `<file>.license` sidecar carrying the same tags;
#   * a matching `[[annotations]]` entry in the root REUSE.toml (anchored globs:
#     `*` matches within a path segment, `**` matches across segments).
# In-file and sidecar information wins over an annotation unless the annotation
# sets `precedence = "override"`; `"aggregate"` combines both.
#
# It also fails when a licence id used anywhere has no LICENSES/<id>.txt, when a
# LICENSES/ file is unused, or when a LICENSES/ file lacks the .txt extension.
# Skipped, as `reuse` does: .git, LICENSES/, LICENSE* and COPYING* files,
# `*.license` sidecars, and empty files. Files ignored by git are skipped too.
#
# Not supported, and reported as a failure rather than silently skipped: nested
# REUSE.toml files and a .reuse/dep5 file.
#
# Usage: julia scripts/spdx-coverage.jl [--self-test] [repo_root]
# Exit:  0 compliant, 1 not compliant, 2 usage error.

using TOML

# REUSE-IgnoreStart
const LICENSE_TAG = r"SPDX-License-Identifier:[ \t]*([^\r\n]*)"
const COPYRIGHT_TAG = r"(?:SPDX-(?:File|Snippet)CopyrightText:|Copyright(?:[ \t]*\([cC]\))?|©)[ \t]*\S"
# REUSE-IgnoreEnd

# --- helpers ---------------------------------------------------------------

# REUSE-IgnoreStart
# Text between the ignore-start and ignore-end marker comments is not scanned for tags.
strip_ignored(s) = replace(s, r"REUSE-IgnoreStart.*?REUSE-IgnoreEnd"s => "")
# REUSE-IgnoreEnd

function text_of(path)
    bytes = read(path)
    s = String(copy(bytes))
    isvalid(s) || (s = String([b < 0x80 ? Char(b) : '?' for b in bytes]))
    return strip_ignored(s)
end

# Licence and exception ids in an SPDX expression. Throws ArgumentError when the
# expression is malformed. Grammar: expr := term (("AND"|"OR") term)*,
# term := "(" expr ")" | id ["+"] ["WITH" id]. Exception ids are returned too,
# because each one needs its own text in LICENSES/.
function license_ids(expr::AbstractString)
    toks = [m.match for m in eachmatch(r"[A-Za-z0-9][A-Za-z0-9.\-]*\+?|\(|\)|\S", expr)]
    isempty(toks) && throw(ArgumentError("empty licence expression"))
    ids = String[]
    pos = 1
    peek() = pos <= length(toks) ? toks[pos] : nothing
    isid(t) = t !== nothing && occursin(r"^[A-Za-z0-9][A-Za-z0-9.\-]*\+?$", t) &&
              !(uppercase(t) in ("AND", "OR", "WITH"))
    function expression()
        term()
        while peek() !== nothing && uppercase(peek()) in ("AND", "OR")
            pos += 1
            term()
        end
    end
    function term()
        t = peek()
        if t == "("
            pos += 1
            expression()
            peek() == ")" || throw(ArgumentError("unbalanced parentheses in `$expr`"))
            pos += 1
        elseif isid(t)
            pos += 1
            push!(ids, endswith(t, "+") ? t[1:end-1] : t)
            if peek() !== nothing && uppercase(peek()) == "WITH"
                pos += 1
                e = peek()
                (isid(e) && !endswith(e, "+")) || throw(ArgumentError("WITH needs an exception id in `$expr`"))
                pos += 1
                push!(ids, e)
            end
        else
            throw(ArgumentError("expected a licence id in `$expr`"))
        end
    end
    expression()
    pos > length(toks) || throw(ArgumentError("unexpected `$(toks[pos])` in `$expr`"))
    return ids
end

struct Info
    licenses::Vector{String}
    has_copyright::Bool
end
Info() = Info(String[], false)

function tags_in(text::AbstractString, problems = String[], where_ = "")
    lic = String[]
    for m in eachmatch(LICENSE_TAG, text)
        try
            append!(lic, license_ids(m.captures[1]))
        catch e
            e isa ArgumentError || rethrow()
            push!(problems, "invalid licence expression" * (isempty(where_) ? "" : " in $where_") * ": " * e.msg)
        end
    end
    return Info(unique(lic), occursin(COPYRIGHT_TAG, text))
end

merge_info(a::Info, b::Info) = Info(unique(vcat(a.licenses, b.licenses)), a.has_copyright || b.has_copyright)

# REUSE.toml glob -> anchored regex.
function glob_regex(glob::AbstractString)
    g = glob  # anchored at the repo root; a leading "/" never matches (as in reuse 5.0.2)
    out = IOBuffer()
    i = 1
    n = lastindex(g)
    while i <= n
        c = g[i]
        if c == '\\' && i < n
            i = nextind(g, i)
            print(out, occursin(r"^[A-Za-z0-9_/]$", string(g[i])) ? string(g[i]) : "\\" * string(g[i]))
        elseif c == '*' && i < n && g[nextind(g, i)] == '*'
            i = nextind(g, i)
            if i < n && g[nextind(g, i)] == '/'
                i = nextind(g, i)
                print(out, "(?:.*/)?")
            else
                print(out, ".*")
            end
        elseif c == '*'
            print(out, "[^/]*")
        elseif c in ".+()[]{}^\$|?"
            print(out, "\\", c)
        else
            print(out, c)
        end
        i = nextind(g, i)
    end
    return Regex("^" * String(take!(out)) * "\$")
end

struct Annotation
    patterns::Vector{Regex}
    info::Info
    precedence::String
end

as_list(x) = x isa AbstractVector ? collect(String, x) : (x === nothing ? String[] : [String(x)])

function load_annotations(root, problems)
    path = joinpath(root, "REUSE.toml")
    isfile(path) || return Annotation[]
    data = try
        TOML.parsefile(path)
    catch e
        push!(problems, "REUSE.toml does not parse: " * sprint(showerror, e))
        return Annotation[]
    end
    get(data, "version", nothing) == 1 || push!(problems, "REUSE.toml: `version = 1` is required")
    anns = Annotation[]
    for (k, a) in enumerate(get(data, "annotations", Any[]))
        pats = as_list(get(a, "path", nothing))
        isempty(pats) && push!(problems, "REUSE.toml annotation $k has no `path`")
        lic = String[]
        for e in as_list(get(a, "SPDX-License-Identifier", nothing))
            try
                append!(lic, license_ids(e))
            catch err
                err isa ArgumentError || rethrow()
                push!(problems, "REUSE.toml annotation $k: invalid licence expression: " * err.msg)
            end
        end
        cp = any(t -> !isempty(strip(t)), as_list(get(a, "SPDX-FileCopyrightText", nothing)))
        prec = String(get(a, "precedence", "closest"))
        prec in ("closest", "aggregate", "override") ||
            push!(problems, "REUSE.toml annotation $k: unknown precedence `$prec`")
        push!(anns, Annotation([glob_regex(p) for p in pats], Info(unique(lic), cp), prec))
    end
    return anns
end

function is_skipped(rel)
    segs = split(rel, '/')
    "LICENSES" in segs[1:end-1] && return true
    occursin(r"^(?:LICEN[CS]E|COPYING)(?:[.\-].*)?$", segs[end]) && return true
    segs[end] == "REUSE.toml" && return true
    endswith(segs[end], ".license") && return true
    return false
end

# --- the check -------------------------------------------------------------

# files: repo-relative paths using '/'. Returns (problems, n_checked, used_licenses).
function lint(root::AbstractString, files::Vector{String})
    problems = String[]
    for f in files
        b = basename(f)
        b == "REUSE.toml" && f != "REUSE.toml" && push!(problems, "nested REUSE.toml is not supported: $f")
        f == ".reuse/dep5" && push!(problems, ".reuse/dep5 is not supported; use REUSE.toml")
    end
    anns = load_annotations(root, problems)
    used = Set{String}()
    checked = 0
    for rel in files
        is_skipped(rel) && continue
        startswith(rel, ".reuse/") && continue
        full = joinpath(root, rel)
        islink(full) && continue
        isfile(full) || continue
        filesize(full) == 0 && continue
        checked += 1
        sidecar = joinpath(root, rel * ".license")
        # A .license sidecar replaces the file's own information (it is not merged).
        own = isfile(sidecar) ? tags_in(text_of(sidecar), problems, rel * ".license") :
                                tags_in(text_of(full), problems, rel)
        # Only the last matching annotation applies.
        last_ann = findlast(a -> any(re -> occursin(re, rel), a.patterns), anns)
        matched = last_ann === nothing ? Annotation[] : [anns[last_ann]]
        info = own
        for a in matched
            if a.precedence == "override"
                info = a.info
            elseif a.precedence == "aggregate"
                info = merge_info(info, a.info)
            else
                # "closest": the file's own information wins, field by field.
                info = Info(isempty(info.licenses) ? a.info.licenses : info.licenses,
                            info.has_copyright || a.info.has_copyright)
            end
        end
        isempty(info.licenses) && push!(problems, "missing licence information: $rel")
        info.has_copyright || push!(problems, "missing copyright information: $rel")
        union!(used, info.licenses)
    end
    # LICENSES/ directory
    present = Set{String}()
    ldir = joinpath(root, "LICENSES")
    if isdir(ldir)
        for name in readdir(ldir)
            if endswith(name, ".txt") && !isfile(joinpath(ldir, name))
                push!(problems, "LICENSES/$name is not a regular file")
            elseif endswith(name, ".txt")
                push!(present, name[1:end-4])
            else
                push!(problems, "LICENSES/$name has no .txt extension")
            end
        end
    end
    for id in sort!(collect(used))
        id in present || push!(problems, "licence `$id` is used but LICENSES/$id.txt is missing")
    end
    for id in sort!(collect(present))
        id in used || push!(problems, "LICENSES/$id.txt is unused")
    end
    return problems, checked, used
end

function tracked_files(root)
    out = read(Cmd(`git -C $root ls-files -z --cached --others --exclude-standard`), String)
    return String[f for f in split(out, '\0') if !isempty(f) && !startswith(f, ".git/")]
end

# --- self-test: planted violations must be rejected ------------------------

# REUSE-IgnoreStart
function self_test()
    fails = 0
    function case(name, setup, expect_ok, needle = "")
        dir = mktempdir()
        try
            setup(dir)
            files = String[]
            for (d, _, fs) in walkdir(dir), f in fs
                push!(files, replace(relpath(joinpath(d, f), dir), '\\' => '/'))
            end
            problems, _, _ = lint(dir, sort!(files))
            ok = isempty(problems)
            good = ok == expect_ok && (expect_ok || isempty(needle) || any(p -> occursin(needle, p), problems))
            println(good ? "  ok: " : "  SELF-TEST FAIL: ", name)
            good || (global self_fails += 1)
        finally
            rm(dir; recursive = true, force = true)
        end
    end
    global self_fails = 0
    w(dir, rel, s) = (mkpath(dirname(joinpath(dir, rel))); write(joinpath(dir, rel), s))
    lic(dir, id) = w(dir, "LICENSES/$id.txt", "text\n")
    hdr = "# SPDX-License-Identifier: MPL-2.0\n# SPDX-FileCopyrightText: 2026 A\nx\n"

    case("tagged file is covered", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", hdr)), true)
    case("missing licence is rejected", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", hdr); w(d, "b.sh", "# SPDX-FileCopyrightText: 2026 A\n")), false, "missing licence information: b.sh")
    case("missing copyright is rejected", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", hdr); w(d, "b.sh", "# SPDX-License-Identifier: MPL-2.0\n")), false, "missing copyright information: b.sh")
    case("untagged file is rejected", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", hdr); w(d, "b.sh", "echo hi\n")), false, "b.sh")
    case("missing licence text is rejected", d -> w(d, "a.sh", hdr), false, "LICENSES/MPL-2.0.txt is missing")
    case("unused licence text is rejected", d -> (lic(d, "MPL-2.0"); lic(d, "MIT"); w(d, "a.sh", hdr)), false, "LICENSES/MIT.txt is unused")
    case("sidecar covers a file", d -> (lic(d, "MPL-2.0"); w(d, "a.png", "bin"); w(d, "a.png.license", hdr)), true)
    case("empty file is ignored", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", hdr); w(d, "e.txt", "")), true)
    case("annotation covers matching files", d -> (lic(d, "MPL-2.0");
        w(d, "REUSE.toml", "version = 1\n[[annotations]]\npath = [\"lib/**\", \"REUSE.toml\"]\nSPDX-FileCopyrightText = \"2026 A\"\nSPDX-License-Identifier = \"MPL-2.0\"\n");
        w(d, "lib/x/y.ex", "defmodule Y do end\n")), true)
    case("annotation does not cover other paths", d -> (lic(d, "MPL-2.0");
        w(d, "REUSE.toml", "version = 1\n[[annotations]]\npath = [\"lib/**\", \"REUSE.toml\"]\nSPDX-FileCopyrightText = \"2026 A\"\nSPDX-License-Identifier = \"MPL-2.0\"\n");
        w(d, "lib/y.ex", "defmodule Y do end\n"); w(d, "test/y.exs", "x\n")), false, "test/y.exs")
    case("unparsable REUSE.toml is rejected", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", hdr); w(d, "REUSE.toml", "version = \n")), false, "does not parse")
    case("nested REUSE.toml is rejected", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", hdr); w(d, "sub/REUSE.toml", "version = 1\n")), false, "nested REUSE.toml")
    case("plain Copyright notice is accepted", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", "# SPDX-License-Identifier: MPL-2.0\n# Copyright 2026 A\n")), true)
    case("LICENSE_CHECK.zig is not exempt", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", hdr); w(d, "LICENSE_CHECK.zig", "const x = 1;\n")), false, "LICENSE_CHECK.zig")
    case("LICENCE and COPYING.md are exempt", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", hdr); w(d, "LICENCE", "t\n"); w(d, "COPYING.md", "t\n")), true)
    case("incomplete expression is rejected", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", "# SPDX-License-Identifier: MPL-2.0 OR\n# SPDX-FileCopyrightText: 2026 A\n")), false, "invalid licence expression")
    case("compound expression needs both texts", d -> (lic(d, "MPL-2.0"); w(d, "a.sh", "# SPDX-License-Identifier: (MPL-2.0 OR MIT)\n# SPDX-FileCopyrightText: 2026 A\n")), false, "LICENSES/MIT.txt is missing")
    case("exception text is required", d -> (lic(d, "GPL-3.0-or-later"); w(d, "a.sh", "# SPDX-License-Identifier: GPL-3.0-or-later WITH GCC-exception-3.1\n# SPDX-FileCopyrightText: 2026 A\n")), false, "LICENSES/GCC-exception-3.1.txt is missing")
    case("exception text is accepted", d -> (lic(d, "GPL-3.0-or-later"); lic(d, "GCC-exception-3.1"); w(d, "a.sh", "# SPDX-License-Identifier: GPL-3.0-or-later WITH GCC-exception-3.1\n# SPDX-FileCopyrightText: 2026 A\n")), true)
    case("sidecar replaces in-file licence", d -> (lic(d, "MIT"); w(d, "a.sh", hdr); w(d, "a.sh.license", "SPDX-License-Identifier: MIT\nSPDX-FileCopyrightText: 2026 A\n")), true)
    case("empty annotation copyright is rejected", d -> (lic(d, "MPL-2.0");
        w(d, "REUSE.toml", "version = 1\n[[annotations]]\npath = \"lib/**\"\nSPDX-FileCopyrightText = \"\"\nSPDX-License-Identifier = \"MPL-2.0\"\n");
        w(d, "lib/y.ex", "x\n")), false, "missing copyright information: lib/y.ex")
    case("only the last matching annotation applies", d -> (lic(d, "MPL-2.0");
        w(d, "REUSE.toml", "version = 1\n[[annotations]]\npath = \"**\"\nSPDX-FileCopyrightText = \"2026 A\"\nSPDX-License-Identifier = \"MPL-2.0\"\n[[annotations]]\npath = \"lib/**\"\nSPDX-License-Identifier = \"MPL-2.0\"\n");
        w(d, "lib/y.ex", "x\n")), false, "missing copyright information: lib/y.ex")
    case("a directory named like a licence text is rejected", d -> (mkpath(joinpath(d, "LICENSES", "MPL-2.0.txt")); w(d, "a.sh", hdr)), false, "not a regular file")
    return self_fails
end
# REUSE-IgnoreEnd

function main(args)
    st = "--self-test" in args
    rest = [a for a in args if a != "--self-test"]
    length(rest) <= 1 || (println(stderr, "usage: spdx-coverage.jl [--self-test] [repo_root]"); return 2)
    if st
        println("== spdx-coverage self-test ==")
        n = self_test()
        n == 0 || (println(stderr, "$n self-test case(s) failed"); return 1)
    end
    root = isempty(rest) ? "." : rest[1]
    problems, checked, used = lint(root, tracked_files(root))
    if !isempty(problems)
        println("SPDX COVERAGE: FAIL — $(length(problems)) problem(s)")
        for p in problems
            println("  - ", p)
        end
        return 1
    end
    println("SPDX COVERAGE: OK — $checked files covered; licences: ", join(sort!(collect(used)), ", "))
    return 0
end

abspath(PROGRAM_FILE) == abspath(@__FILE__) && exit(main(ARGS))
