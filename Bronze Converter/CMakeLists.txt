cmake_minimum_required(VERSION 3.22)

if(APPLE)
    # Binário universal: Macs Intel (x86_64) e Apple Silicon (arm64).
    set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "Intel e Apple Silicon")
    set(CMAKE_OSX_DEPLOYMENT_TARGET 12.0 CACHE STRING "Minimum macOS version")
endif()

project(BronzeConverter VERSION 0.1.0 LANGUAGES C CXX)
if(NOT CMAKE_SIZEOF_VOID_P EQUAL 8)
    message(FATAL_ERROR "Bronze Converter requires a 64-bit build.")
endif()
if(WIN32 AND NOT CMAKE_SYSTEM_PROCESSOR MATCHES "^(AMD64|amd64|x86_64|X86_64)$")
    message(FATAL_ERROR "Select the x64 toolchain on Windows.")
endif()
if(APPLE AND NOT CMAKE_OSX_ARCHITECTURES MATCHES "^(arm64|x86_64|arm64;x86_64|x86_64;arm64)$")
    message(FATAL_ERROR "Build for arm64, x86_64 or both.")
endif()
if(MSVC)
    add_compile_options(/utf-8)
endif()

if(POLICY CMP0135)
    cmake_policy(SET CMP0135 NEW)
endif()
include(FetchContent)
FetchContent_Declare(juce
    URL https://codeload.github.com/juce-framework/JUCE/tar.gz/refs/tags/8.0.8
    URL_HASH SHA256=08ABD711EB0345972974D589648F5C8829CB478BC513DDB34836664B0B36D152)
FetchContent_Declare(vst2
    URL https://codeload.github.com/Xaymar/vst2sdk/tar.gz/339d4f31590bf77c0d0d248e09a380ac6285e069
    URL_HASH SHA256=AC049EC9AF68EB13EED77B9CCCCEC8530A91AC4A7A122D8E860A1839BF16255E)
FetchContent_MakeAvailable(juce vst2)

juce_add_gui_app(BronzeConverter
    PLUGINHOST_AU TRUE
    PRODUCT_NAME "Bronze Converter"
    ICON_BIG "${CMAKE_CURRENT_SOURCE_DIR}/Desktop/icons/icon.png"
    BUNDLE_ID "com.hookdeveloper.bronzesamplerconverter.engine"
    # O motor roda em segundo plano: as janelas dos plugins abrem, mas sem um
    # segundo ícone no Dock ao lado da interface.
    PLIST_TO_MERGE "<plist><dict><key>LSUIElement</key><true/></dict></plist>"
    COMPANY_NAME "Bronze Converter")
target_sources(BronzeConverter PRIVATE Source/Main.cpp Source/Instrument.cpp Source/Sampling.cpp Source/Export.cpp Source/MappingView.cpp Source/MappingBridge.cpp)
target_include_directories(BronzeConverter SYSTEM PRIVATE "${vst2_SOURCE_DIR}/include")
target_compile_features(BronzeConverter PRIVATE cxx_std_20)
target_compile_definitions(BronzeConverter PRIVATE
    JUCE_PLUGINHOST_VST3=1 JUCE_WEB_BROWSER=0 JUCE_USE_CURL=0)
if(APPLE)
    # PLUGINHOST_AU (acima) liga o host de Audio Unit, AUv2 e AUv3. O AUv3 abre
    # de forma assíncrona e o motor gira o loop de mensagens enquanto espera.
    target_compile_definitions(BronzeConverter PRIVATE JUCE_MODAL_LOOPS_PERMITTED=1)
endif()
target_link_libraries(BronzeConverter PRIVATE
    juce::juce_audio_processors juce::juce_audio_devices juce::juce_recommended_config_flags)
