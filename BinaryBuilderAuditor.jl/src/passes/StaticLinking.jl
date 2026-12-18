using BinaryBuilderToolchains: with_cxx_csls
using JLLGenerator: exported_names
export audit_static_libraries

struct LinkJob
    rel_path::String
    abs_path::String
    inputs::Vector{String}
    # Where the dynamic libraries among `inputs` find their own dependencies
    search_dirs::Vector{String}
    system_deps::Vector{String}
    # The directories the link may read from, besides the toolchain's
    roots::Vector{String}
end

"""
    link_job(artifact_dir, libs, info::AuditInfo, archive::JLLStaticLibraryProduct)

The trial link of `archive`, one of `libs` in `artifact_dir`.  Each dependency is linked
as its archive if it has one (adding that archive's own dependencies), and as its dynamic
library otherwise.  Returns `(job, unknown, unavailable)`, where `job` is `nothing` unless
both are empty: `unknown` names each listed library that its JLL does not have, and
`unavailable` names each JLL whose files are not available.
"""
function link_job(artifact_dir::String, libs::Vector{<:AbstractJLLProduct}, info::AuditInfo,
                  archive::JLLStaticLibraryProduct)
    own_info = AuditDependencyInfo(libs; artifact_dir)
    inputs = String[]
    system_deps = copy(archive.system_deps)
    unknown = String[]
    unavailable = String[]

    # Each dependency, with the name of the JLL that lists it (`nothing` for this one)
    queue = Tuple{Union{Nothing,Symbol},JLLLibraryDep}[(nothing, dep) for dep in archive.deps]
    seen = Set{Tuple{Union{Nothing,Symbol},Symbol}}()
    while !isempty(queue)
        lister_name, dep = popfirst!(queue)
        jll_name = dep.mod === nothing ? lister_name : dep.mod
        (jll_name, dep.varname) in seen && continue
        push!(seen, (jll_name, dep.varname))

        dep_info = jll_name === nothing ? own_info : get(info.deps, jll_name, nothing)
        if dep_info === nothing || dep_info.artifact_dir === nothing
            push!(unavailable, string(jll_name))
            continue
        end
        static_idx = findfirst(l -> isa(l, JLLStaticLibraryProduct) && l.varname == dep.varname, dep_info.libs)
        dynamic_idx = findfirst(l -> isa(l, JLLLibraryProduct) && dep.varname in exported_names(l), dep_info.libs)
        if static_idx !== nothing
            lib = dep_info.libs[static_idx]
            push!(inputs, joinpath(dep_info.artifact_dir, lib.path))
            append!(system_deps, lib.system_deps)
            append!(queue, [(jll_name, d) for d in lib.deps])
        elseif dynamic_idx !== nothing
            push!(inputs, joinpath(dep_info.artifact_dir, dep_info.libs[dynamic_idx].path))
        else
            jll_desc = jll_name === nothing ? "this JLL" : "'$(jll_name)'"
            push!(unknown, "'$(dep.varname)' of $(jll_desc)")
        end
    end
    if !isempty(unknown) || !isempty(unavailable)
        return nothing, unique(unknown), sort(unique(unavailable))
    end

    # Dynamic libraries find their own dependencies next to any library we know of
    roots = String[]
    search_dirs = String[]
    for dep_info in (own_info, values(info.deps)...)
        dep_info.artifact_dir === nothing && continue
        push!(roots, dep_info.artifact_dir)
        for lib in dep_info.libs
            if isa(lib, JLLLibraryProduct)
                push!(search_dirs, dirname(joinpath(dep_info.artifact_dir, lib.path)))
            end
        end
    end
    job = LinkJob(archive.path, joinpath(artifact_dir, archive.path), inputs,
                  unique(search_dirs), unique(system_deps), unique(roots))
    return job, String[], String[]
end

"""
    link_args(job::LinkJob, platform, out; builtins = nothing)

Compiler driver arguments to link all of `job`'s archive into the dynamic library `out`,
with nothing but the libraries `job` lists (plus `builtins`, and the MinGW runtime on
Windows).
"""
function link_args(job::LinkJob, platform::AbstractPlatform, out::String;
                   builtins::Union{Nothing,String} = nothing)
    libs = String[]
    for name in job.system_deps
        if Sys.iswindows(platform) && name in ("msvcrt", "ucrt")
            # The platform decides the C runtime, which is linked below
            continue
        elseif startswith(name, "framework:")
            append!(libs, ["-framework", name[length("framework:")+1:end]])
        else
            push!(libs, "-l$(name)")
        end
    end
    if Sys.iswindows(platform)
        # Every DLL needs the MinGW runtime, with the platform's C runtime
        crt = get(tags(platform), "libc", "msvcrt")
        append!(libs, ["-Wl,--start-group", "-lmingw32", "-lmingwex", "-lmoldname", "-l$(crt)", "-lkernel32", "-Wl,--end-group"])
    end
    if builtins !== nothing
        push!(libs, builtins)
    end
    if Sys.isapple(platform)
        return String["-dynamiclib", "-nodefaultlibs", "-o", out, "-Wl,-force_load,$(job.abs_path)", job.inputs...,
                      libs..., "-Wl,-undefined,error", "-Wl,-t"]
    end
    rpath_links = Sys.iswindows(platform) ? String[] : String["-Wl,-rpath-link,$(d)" for d in job.search_dirs]
    return String["-shared", "-nodefaultlibs", "-o", out,
                  "-Wl,--whole-archive", job.abs_path, "-Wl,--no-whole-archive",
                  "-Wl,--start-group", job.inputs..., "-Wl,--end-group",
                  rpath_links..., libs..., "-Wl,--no-undefined", "-Wl,-t"]
end

# The files in a linker's `-t` listing that are not within `roots`, once symlinks and `..`
# are resolved
function files_outside(trace::AbstractString, roots::Vector{String})
    allowed = [realpath(r) for r in roots if ispath(r)]
    outside = String[]
    for m in eachmatch(r"(/[^\s()]+)", trace)
        path = m.captures[1]
        isfile(path) || continue
        if !any(root -> path_within(realpath(path), root), allowed)
            push!(outside, path)
        end
    end
    return unique(outside)
end

"""
    run_links(platform, jobs::Vector{LinkJob})

Runs each link of `jobs` with the C toolchain for `platform`, in the toolchain's
environment only.  Returns, for each, `nothing` if it linked, or what went wrong.
"""
function run_links(platform::AbstractPlatform, jobs::Vector{LinkJob})
    toolchain, toolchain_prefix = deployed_link_toolchain(platform)
    base_env = Dict{String,String}("PATH" => "/usr/bin:/bin", "HOME" => tempdir())
    return with_cxx_csls(path_appending_merge(toolchain_env(toolchain, toolchain_prefix), base_env)) do env
        cc = env[string(first(toolchain.env_prefixes), "CC")]
        builtins = String(strip(read(setenv(`$(cc) -print-libgcc-file-name`, env), String)))
        builtins = isfile(builtins) ? builtins : nothing
        mktempdir() do out_dir
            map(enumerate(jobs)) do (i, job)
                out = joinpath(out_dir, "trial_$(i).$(platform_dlext(platform))")
                # Not `capture_output()`: the `-t` listing (stdout) is kept apart from errors
                trace, errors = IOBuffer(), IOBuffer()
                cmd = setenv(`$(cc) $(link_args(job, platform, out; builtins))`, env)
                proc = run(pipeline(ignorestatus(cmd); stdout = trace, stderr = errors))
                if !success(proc)
                    return String(take!(errors))
                end
                # Nothing from this machine may make the link succeed
                outside = files_outside(String(take!(trace)), [job.roots..., toolchain_prefix, out_dir])
                if !isempty(outside)
                    return "Linked, but read files from outside of the toolchain and the libraries it was given: $(join(outside, ", "))"
                end
                return nothing
            end
        end
    end
end

# The start of a linker's errors
function link_failure_message(output::AbstractString; max_lines::Int = 20)
    lines = [l for l in split(output, '\n') if !isempty(strip(l))]
    if length(lines) > max_lines
        lines = vcat(lines[1:max_lines], "... ($(length(lines) - max_lines) more lines)")
    end
    return join(lines, '\n')
end

"""
    check_static_links!(pass_results, artifact_dir, libs, info::AuditInfo; platform)

Check that each static archive among `libs` links with only the libraries its product
lists as dependencies, by linking all of it into a dynamic library, adding to
`pass_results` under `"static_links"`.  `info.deps` must hold every JLL those lists lead
to, including indirect ones.  An archive that lists a library its JLL does not have
fails; one whose dependencies' files are not available is reported with a warning.
"""
function check_static_links!(pass_results::Dict{String,Vector{PassResult}}, artifact_dir::String,
                             libs::Vector{<:AbstractJLLProduct}, info::AuditInfo;
                             platform::AbstractPlatform)
    pass_name = "static_links"
    jobs = LinkJob[]
    for lib in libs
        isa(lib, JLLStaticLibraryProduct) || continue
        job, unknown, unavailable = link_job(artifact_dir, libs, info, lib)
        if !isempty(unknown)
            push_result!(pass_results, pass_name, :fail, lib.path, "Lists libraries that do not exist: $(join(unknown, ", "))")
            continue
        elseif !isempty(unavailable)
            names = join(("'$(name)'" for name in unavailable), ", ")
            push_result!(pass_results, pass_name, :warn, lib.path, "Not checked, as the files of $(names) are not available")
            continue
        end
        push!(jobs, job)
    end
    isempty(jobs) && return nothing
    for (job, problem) in zip(jobs, run_links(platform, jobs))
        if problem === nothing
            push_result!(pass_results, pass_name, :success, job.rel_path,
                         "Links as a dynamic library, with all of its members")
        else
            push_result!(pass_results, pass_name, :fail, job.rel_path,
                         "Unable to link as a dynamic library with all of its members:\n$(link_failure_message(problem))")
        end
    end
    return nothing
end

"""
    audit_static_libraries(artifact_dir, libs, info::AuditInfo; platform)

Audits the static archives of a JLL as it is published: `libs` are the library products
of its build for `platform`, in `artifact_dir`, and `info.deps` describes every JLL their
dependencies lead to, including indirect ones (see `AuditDependencyInfo(::JLLInfo, platform)`).
Returns the pass results; use `success()` on them to see whether the archives pass.

Checks:
- `static_links`: each archive links with only the libraries its product lists (see
  `check_static_links!()`).
"""
function audit_static_libraries(artifact_dir::String, libs::Vector{<:AbstractJLLProduct},
                                info::AuditInfo; platform::AbstractPlatform)
    pass_results = Dict{String,Vector{PassResult}}()
    check_static_links!(pass_results, artifact_dir, libs, info; platform)
    return pass_results
end
