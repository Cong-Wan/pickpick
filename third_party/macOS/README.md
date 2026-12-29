# macOS OpenCV 4.14.0

基线 `8d0b54b` 的 `3rdPart/opencv` 安装树整体移至此处。[opencv.sha256](opencv.sha256) 按相对路径记录全部 262 个安装文件，包含 17 个静态归档、头文件、CMake 导出、许可证和数据。可在本目录执行 `shasum -a 256 -c opencv.sha256`。配置通过 `lib/cmake/opencv4` 相对回溯安装前缀。

归档使用 arm64，现存对象最低系统版本为 macOS 13.0。消费端为 C++20、`CMAKE_OSX_ARCHITECTURES=arm64`、`CMAKE_OSX_DEPLOYMENT_TARGET=14.0`，加载 core、imgproc、imgcodecs、features2d、calib3d 和 flann。桥接脚本逐成员检查架构、最低系统版本及归档链接顺序。

OpenCV 使用 Apache-2.0，内含组件许可见 `opencv/share/licenses/opencv4`。本轮原样复用基线，无新增补丁。历史源包摘要、完整编译缓存和早期补丁记录未随该树入库，不能从安装树推定。待引入源码重建时补录。
