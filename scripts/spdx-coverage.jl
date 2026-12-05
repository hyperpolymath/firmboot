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
const COPYRIGHT_TAG = r"(?:SPDX-(?:File|Snippet)CopyrightText:|Copyright[ \t]*\([cC]\)|©)[ \t]*\S"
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

# License ids in an SPDX expression: drop operators and WITH-exceptions, trailing '+'.
function license_ids(expr::AbstractString)
    ids = String[]
    skip_next = false
    for m in eachmatch(r"[A-Za-z0-9][A-Za-z0-9.+\-]*|\(|\)", expr)
        tok = m.match
        (tok == "(" || tok == ")") && continue
        up = uppercase(tok)
        if skip_next
            skip_next = false
            continue
        end
        if up == "WITH"
            skip_next = true
            continue
        end
        up in ("AND", "OR") && continue
        push!(ids, endswith(tok, "+") ? tok[1:end-1] : tok)
    end
    return ids
end

struct Info
    licenses::Vector{String}
    has_copyright::Bool
end
Info() = Info(String[], false)

function tags_in(text::AbstractString)
    lic = String[]
    for m in eachmatch(LICENSE_TAG, text)
        append!(lic, license_ids(m.captures[1]))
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
            append!(lic, license_ids(e))
        end
        cp = !isempty(as_list(get(a, "SPDX-FileCopyrightText", nothing)))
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
    startswith(segs[end], "LICENSE") && return true
    startswith(segs[end], "COPYING") && return true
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
        isfile(full) || continue
        filesize(full) == 0 && continue
        checked += 1
        own = tags_in(text_of(full))
        sidecar = joinpath(root, rel * ".license")
        isfile(sidecar) && (own = merge_info(own, tags_in(text_of(sidecar))))
        matched = [a for a in anns if any(re -> occursin(re, rel), a.patterns)]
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
            if endswith(name, ".txt")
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
