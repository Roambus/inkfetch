cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "close_channel.cpp"
  "flutter_window.cpp"
  "hosts.cpp"
  "hosts_channel.cpp"
  "main.cpp"
  "native_store.cpp"
  "payload.cpp"
  "proxy_channel.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "window_channel.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# 单文件壳在解包前就要由 Windows 加载器启动，不能依赖旁边的
# VCRUNTIME140.dll/MSVCP140.dll。只静态化 EXE 及其 wrapper；
# flutter_wrapper_plugin 必须继续匹配插件自身的 /MD。
if(MSVC)
  foreach(crt_target ${BINARY_NAME} flutter_wrapper_app)
    target_compile_options(${crt_target} PRIVATE
      "$<$<CONFIG:Debug>:/MTd>"
      "$<$<NOT:$<CONFIG:Debug>>:/MT>")
  endforeach()
endif()

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# 源码里有中文注释，统一按 UTF-8 编译，避免默认代码页（GBK）下告警/解析错误。
target_compile_options(${BINARY_NAME} PRIVATE "/utf-8")

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib")
# SetWindowSubclass：在 Flutter 视图子窗口上补无边框窗口的边框命中测试。
target_link_libraries(${BINARY_NAME} PRIVATE "comctl32.lib")
# Windows 自带压缩库（Compression API），用于单文件版内嵌资源。
target_link_libraries(${BINARY_NAME} PRIVATE "cabinet.lib")
# InternetSetOption：设置系统代理后通知系统刷新。
target_link_libraries(${BINARY_NAME} PRIVATE "wininet.lib")
# SHFileOperation：将不再需要的下载文件移入系统回收站。
target_link_libraries(${BINARY_NAME} PRIVATE "shell32.lib")
# ITaskbarList3 任务栏进度条与托盘通知。
target_link_libraries(${BINARY_NAME} PRIVATE "ole32.lib" "uuid.lib" "crypt32.lib")

# 单文件版：引擎和插件 DLL 在运行时才解到临时目录，因此改成延迟加载，
# 由 payload.cpp 里的 DelayLoadHook 按绝对路径 LoadLibrary。
#
# 这里漏掉一个插件 DLL，单文件版就会在加载阶段直接
# STATUS_DLL_NOT_FOUND (0xC0000135) 退出——窗口都没机会出现，
# payload 里的解包逻辑根本轮不到执行。connectivity_plus 就是这样漏过一次：
# 它的 CMake 会把插件 DLL 静态写进导入表，不主动延迟加载就会在
# 「exe 同目录什么都没有」的纯净环境里起不来。
target_link_options(${BINARY_NAME} PRIVATE
  "/DELAYLOAD:flutter_windows.dll"
  "/DELAYLOAD:url_launcher_windows_plugin.dll"
  "/DELAYLOAD:connectivity_plus_plugin.dll"
  "/DELAYLOAD:flutter_onnxruntime_plugin.dll"
  "/DELAYLOAD:dwmapi.dll"
  "delayimp.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)


