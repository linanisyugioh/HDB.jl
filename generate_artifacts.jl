using Pkg
using Pkg.Artifacts
using Pkg.BinaryPlatforms
using Tar
using CodecZlib
using TranscodingStreams
using SHA

const GITHUB_REPO = "linanisyugioh/HDB.jl"
const ARTIFACT_NAME = "hdb_library"
const RELEASE_TAG = get(ARGS, 1, "v0.2.0")

# 打包指定文件为 artifact 的 tar.gz，返回 (tree_hash, tar_gz_file, sha256)
# 注意：不使用 create_artifact，避免在 Windows 上生成缺少执行权限 ACL 的本地 artifact 目录
#      (该目录会导致 dlopen 报 Access is denied)。使用者安装时由 Pkg 从 Release 下载解包。
function build_platform_artifact(files::Vector{String}, tar_gz_file::String)
    tmp_dir = mktempdir()
    for src in files
        cp(src, joinpath(tmp_dir, basename(src)); force=true)
    end
    tree = Base.SHA1(Pkg.GitTools.tree_hash(tmp_dir))

    output_file = replace(tar_gz_file, r"\.gz$" => "")
    Tar.create(tmp_dir, output_file)
    open(tar_gz_file, "w") do out
        stream = GzipCompressorStream(out)
        open(output_file, "r") do input
            write(stream, read(input))
        end
        close(stream)
    end
    rm(output_file; force=true)

    digest = bytes2hex(open(SHA.sha256, tar_gz_file))
    return tree, tar_gz_file, digest
end

windows_files = ["./release/hdb.dll", "./release/hdbclient.dll"]
linux_files = ["./release/libhdb.so", "./release/libhdbclient.so"]

win_dir, win_tar, win_sha = build_platform_artifact(windows_files, "release/hdb_windows_x64.tar.gz")
println("Windows artifact: ", win_dir)
println("  tar.gz: ", win_tar, " sha256=", win_sha)

linux_dir, linux_tar, linux_sha = build_platform_artifact(linux_files, "release/hdb_linux_x64.tar.gz")
println("Linux artifact: ", linux_dir)
println("  tar.gz: ", linux_tar, " sha256=", linux_sha)

bind_artifact!(
    "Artifacts.toml",
    ARTIFACT_NAME,
    win_dir;
    platform = Platform("x86_64", "windows"),
    lazy = false,
    force = true,
    download_info = [
        ("https://github.com/$(GITHUB_REPO)/releases/download/$(RELEASE_TAG)/$(basename(win_tar))", win_sha)
    ]
)

bind_artifact!(
    "Artifacts.toml",
    ARTIFACT_NAME,
    linux_dir;
    platform = Platform("x86_64", "linux"),
    lazy = false,
    force = true,
    download_info = [
        ("https://github.com/$(GITHUB_REPO)/releases/download/$(RELEASE_TAG)/$(basename(linux_tar))", linux_sha)
    ]
)

println("Artifacts.toml updated (release tag: $(RELEASE_TAG))")
