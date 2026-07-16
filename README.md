# Windows libmpv 静态依赖构建

这个仓库基于 mpv 官方 MinGW CI 脚本，产出一个使用静态第三方依赖的
Windows `libmpv` SDK：

```text
artifact/
├── libmpv.dll
├── libmpv.dll.a
└── include/
    └── mpv/
        ├── client.h
        ├── render.h
        ├── render_gl.h
        └── stream_cb.h
```

这里的“静态”是指 FFmpeg、libplacebo、libass、dav1d、curl、shaderc、
SPIRV-Cross、MinGW 运行库等被链接进 `libmpv.dll`。DLL 仍会正常导入
Windows 系统 DLL。由于 Vulkan Loader 在 Windows 上不支持官方静态构建，
本构建关闭 Vulkan，保留 D3D11 和 OpenGL。

## GitHub Actions

推送后，`.github/workflows/build.yml` 会分别生成 x86_64 和 i686 两个 artifact。
也可以在 Actions 页面手动运行。

## 本地构建

建议使用 Ubuntu 24.04，并安装与工作流相同的依赖。x86_64 示例：

```bash
export TARGET=x86_64-w64-mingw32
export RUST_TARGET=x86_64-pc-windows-gnu
./build-mingw.sh
```

i686 使用：

```bash
export TARGET=i686-w64-mingw32
export RUST_TARGET=i686-pc-windows-gnu
./build-mingw.sh
```

只构建依赖、不构建 mpv：

```bash
./build-mingw.sh deps
```

默认从你的 fork `https://github.com/178meorg/mpv` 的 `master` 分支拉取源码。
可以用 `MPV_REF` 指定远端分支、标签或提交，
也可以用 `MPV_SOURCE_DIR` 指向已有的 mpv 源码目录：

```bash
MPV_REF=v0.40.0 ./build-mingw.sh
MPV_SOURCE_DIR=/path/to/mpv ./build-mingw.sh
```

从旧版共享依赖脚本切换后，建议先删除旧缓存：

```bash
rm -rf mingw_prefix mingw_build artifact
```

构建结束时脚本会检查 `libmpv.dll` 的导入表；如果仍依赖 FFmpeg、
libplacebo、libstdc++、libwinpthread 等外部 DLL，构建会失败。
