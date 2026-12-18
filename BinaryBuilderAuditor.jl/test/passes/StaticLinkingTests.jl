using Test, BinaryBuilderAuditor, JLLGenerator, BinaryBuilderToolchains, Base.BinaryPlatforms, Pkg
using BinaryBuilderAuditor: files_outside, link_args, LinkJob, PassResult

@testset "files_outside" begin
    mktempdir() do root
        mktempdir() do elsewhere
            inside, outside = joinpath(root, "libz.a"), joinpath(elsewhere, "libc.so")
            touch(inside); touch(outside)
            # Archive members are listed as `(archive)member`, and only existing files count
            trace = "$(inside)\n($(outside))member.o\n/nonexistent/libfoo.so\n"
            @test files_outside(trace, [root]) == [outside]
            @test isempty(files_outside(trace, [root, elsewhere]))

            # Paths are resolved first, so neither a symlink nor `..` leads out of a root
            symlink(outside, joinpath(root, "libc.so"))
            dotdot = joinpath(root, "..", basename(elsewhere), "libc.so")
            @test files_outside("$(joinpath(root, "libc.so"))\n$(dotdot)\n", [root]) ==
                  [joinpath(root, "libc.so"), dotdot]
        end
    end
end

@testset "Windows C runtimes" begin
    # The platform alone decides which C runtime a Windows link gets
    job = LinkJob("lib/libz.a", "/p/lib/libz.a", String[], String[], ["kernel32", "msvcrt", "ucrt"], String[])
    for (platform, crt, other) in ((Platform("x86_64", "windows"), "-lmsvcrt", "-lucrt"),
                                   (Platform("x86_64", "windows"; libc="ucrt"), "-lucrt", "-lmsvcrt"))
        args = link_args(job, platform, "/out/trial.dll")
        @test count(==(crt), args) == 1
        @test other ∉ args
    end
end

@testset "AuditDependencyInfo from JLL.toml" begin
    platform = Platform("x86_64", "linux")
    libs = AbstractJLLProduct[JLLLibraryProduct(:libz, "lib/libz.so.1", [], []), JLLStaticLibraryProduct(:libz, "lib/libz.a")]
    mktempdir() do depot
        pushfirst!(DEPOT_PATH, depot)
        try
            # Only library products are kept, and the artifact is found in the depots
            treehash = Pkg.Artifacts.create_artifact(dir -> touch(joinpath(dir, "marker")))
            build(artifact) = JLLBuildInfo(; src_version = "1.0", platform, name = "Zlib", artifact,
                                           licenses = [JLLBuildLicense("LICENSE.md", JLLGenerator.get_license_text("MIT"))],
                                           products = [libs..., JLLExecutableProduct(:zpipe, "bin/zpipe")])
            jll(artifact) = JLLInfo(; name = "Zlib", version = v"1.0.0", builds = [build(artifact)])
            info = AuditDependencyInfo(jll(JLLArtifactBinding(; treehash = bytes2hex(treehash.bytes))), platform)
            @test info.libs == libs
            @test isfile(joinpath(info.artifact_dir, "marker"))

            # An artifact that is not installed, or a library bundled with Julia, has no files here
            missing_artifact = JLLArtifactBinding(; treehash = "0"^40)
            @test AuditDependencyInfo(jll(missing_artifact), platform).artifact_dir === nothing
            @test AuditDependencyInfo(jll(JuliaBundledPath("private_shlibdir")), platform).artifact_dir === nothing
        finally
            popfirst!(DEPOT_PATH)
        end
    end
end

for target_platform in (Platform("x86_64", "linux"), Platform("aarch64", "macos"; os_version=v"20"))
@testset "check_static_links! - $(triplet(target_platform))" begin
    toolchain = CToolchain(CrossPlatform(BBHostPlatform() => target_platform); use_ccache=false)
    source(name) = joinpath(dirname(@__DIR__), "source", "$(name).c")
    sonames = Dict("libplus" => versioned_shlib("libplus", 1, target_platform),
                   "libmult" => versioned_shlib("libmult", 2, target_platform))

    # Build `libplus` and `libmult` (which calls `plus`) into `dir/lib`, as shared libraries
    # and as archives; `libmult` is linked against the `libplus` in `plus_dir/lib`
    function build(dir; names = ("libplus", "libmult"), plus_dir = dir, shared = true)
        libdir = joinpath(dir, "lib")
        mkpath(libdir)
        with_toolchains([toolchain]) do _, env
            for name in names
                if shared
                    extra = name == "libmult" ? [joinpath(plus_dir, "lib", sonames["libplus"])] : String[]
                    run(setenv(`$(env["CC"]) -o $(joinpath(libdir, sonames[name])) -shared $(source(name)) $(extra) $(soname_flag(target_platform, sonames[name]))`, env))
                end
                obj = joinpath(libdir, "$(name).o")
                run(setenv(`$(env["CC"]) -c -fPIC -o $(obj) $(source(name))`, env))
                run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "$(name).a")) $(obj)`, env))
                rm(obj)
            end
        end
    end

    # Library products as `JLL.toml` describes them
    shared(name; deps = JLLLibraryDep[]) = JLLLibraryProduct(Symbol(name), joinpath("lib", sonames[name]), deps, String[])
    archive(name; deps = JLLLibraryDep[], system_deps = String[]) =
        JLLStaticLibraryProduct(Symbol(name), "lib/$(name).a"; deps, system_deps)

    function audit(dir, libs; info = AuditInfo())
        return audit_static_libraries(dir, AbstractJLLProduct[libs...], info; platform = target_platform)
    end
    outcome(results, path) = only(r for r in results["static_links"] if r.identifier == path)

    mktempdir() do prefix
        build(prefix)
        plus_dep = JLLLibraryDep(nothing, :libplus)

        # Each archive links with what its product lists
        results = audit(prefix, [
            shared("libplus"), archive("libplus"),
            shared("libmult"; deps = [plus_dep]), archive("libmult"; deps = [plus_dep]),
        ])
        @test success(results)
        @test outcome(results, "lib/libplus.a").status == :success
        @test outcome(results, "lib/libmult.a").status == :success

        # Listing less than it needs does not link, and the linker says why
        results = audit(prefix, [shared("libplus"), archive("libmult")])
        @test !success(results)
        failure = outcome(results, "lib/libmult.a")
        @test failure.status == :fail && contains(failure.message, "plus")
    end

    # A dependency's archive is linked from where its JLL's artifact is
    mktempdir() do dir
        dep, prefix = joinpath(dir, "dep"), joinpath(dir, "prefix")
        build(dep; names = ("libplus",))
        build(prefix; names = ("libmult",), shared = false)
        plus_libs = AbstractJLLProduct[shared("libplus"), archive("libplus")]
        mult = archive("libmult"; deps = [JLLLibraryDep(:Plus_jll, :libplus)], system_deps = ["c"])
        info = AuditInfo(Dict(:Plus_jll => AuditDependencyInfo(plus_libs; artifact_dir = dep)))
        @test outcome(audit(prefix, [mult]; info), "lib/libmult.a").status == :success

        # Without its files, the archive cannot be checked, which is a warning
        for away in (AuditInfo(Dict(:Plus_jll => AuditDependencyInfo(plus_libs))), AuditInfo())
            results = audit(prefix, [mult]; info = away)
            @test !success(results)
            warning = outcome(results, "lib/libmult.a")
            @test warning.status == :warn && contains(warning.message, "Plus_jll")
        end

        # Listing a library that the JLL does not have fails, even when nothing needs it
        for (dep, desc) in ((JLLLibraryDep(:Plus_jll, :libnope), "'libnope' of 'Plus_jll'"),
                            (JLLLibraryDep(nothing, :libnope), "'libnope' of this JLL"))
            nope = archive("libmult"; deps = [mult.deps..., dep], system_deps = ["c"])
            failure = outcome(audit(prefix, [nope]; info), "lib/libmult.a")
            @test failure.status == :fail && contains(failure.message, desc)
        end
    end

    # Nothing is linked that the products do not list, except for the compiler's builtins
    # (here `__divti3`), which a shared library links statically, never listing them
    if Sys.islinux(target_platform)
        mktempdir() do prefix
            libdir = joinpath(prefix, "lib")
            mkpath(libdir)
            write(joinpath(prefix, "quot.c"), "__int128 quot(__int128 a, __int128 b) { return a / b; }\n")
            write(joinpath(prefix, "wave.c"), "double sin(double);\ndouble wave(double x) { return sin(x); }\n")
            with_toolchains([toolchain]) do _, env
                for name in ("quot", "wave")
                    obj = joinpath(libdir, "$(name).o")
                    run(setenv(`$(env["CC"]) -c -fPIC -o $(obj) $(joinpath(prefix, "$(name).c"))`, env))
                    run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "lib$(name).a")) $(obj)`, env))
                    rm(obj)
                end
            end
            check(name, system_deps) = outcome(audit(prefix, [archive(name; system_deps)]), "lib/$(name).a")
            @test check("libquot", ["c"]).status == :success
            # ... and `libm` is not linked unless the product lists it
            failure = check("libwave", ["c"])
            @test failure.status == :fail && contains(failure.message, "sin")
            @test check("libwave", ["c", "m"]).status == :success
        end
    end

    # Archives must be position-independent, as they may be linked into a shared library
    if Sys.islinux(target_platform)
        mktempdir() do prefix
            libdir = joinpath(prefix, "lib")
            mkpath(libdir)
            write(joinpath(prefix, "count.c"), "int counter;\nint bump(void) { return ++counter; }\n")
            with_toolchains([toolchain]) do _, env
                obj = joinpath(libdir, "count.o")
                run(setenv(`$(env["CC"]) -c -fno-pic -o $(obj) $(joinpath(prefix, "count.c"))`, env))
                run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "libcount.a")) $(obj)`, env))
                rm(obj)
            end
            failure = outcome(audit(prefix, [archive("libcount")]), "lib/libcount.a")
            @test failure.status == :fail && contains(failure.message, "-fPIC")
        end
    end
end
end
