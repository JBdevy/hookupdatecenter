#!/usr/bin/env python3
from pathlib import Path
import hashlib, json
root=Path(__file__).resolve().parent.parent
objects={}
def uid(key): return hashlib.sha1(key.encode()).hexdigest()[:24].upper()
def add(key,body): identifier=uid(key);objects[identifier]=body;return identifier
def q(value): return json.dumps(str(value))
def arr(values): return '('+','.join(values)+')'
files=sorted(p for folder in ['Core','Application','Apple'] for p in (root/folder).rglob('*') if p.suffix in ['.swift','.cpp','.mm','.c','.h','.hpp'])
refs={}
for p in files:
 rel=p.relative_to(root).as_posix();typ={'.c':'sourcecode.c.c','.swift':'sourcecode.swift','.cpp':'sourcecode.cpp.cpp','.mm':'sourcecode.cpp.objcpp','.h':'sourcecode.c.h','.hpp':'sourcecode.cpp.h'}[p.suffix]
 refs[rel]=add('file:'+rel,f'isa = PBXFileReference; lastKnownFileType = {typ}; path = {q(rel)}; sourceTree = SOURCE_ROOT;')
languageRefs=[]
for language in ['en','pt-BR']:
 languageRefs.append(add('language:'+language, f'isa = PBXFileReference; lastKnownFileType = text.plist.strings; name = {q(language)}; path = {q("Apple/Resources/"+language+".lproj/Localizable.strings")}; sourceTree = SOURCE_ROOT;'))
localization=add('localization',f'isa = PBXVariantGroup; children = {arr(languageRefs)}; name = Localizable.strings; sourceTree = "<group>";')
icon=add('composerIcon','isa = PBXFileReference; lastKnownFileType = folder.icon; path = Apple/CatLiveIcon.icon; sourceTree = SOURCE_ROOT;')
assets=add('assets','isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = Apple/Assets.xcassets; sourceTree = SOURCE_ROOT;')
clickSound=add('clickSound', 'isa = PBXFileReference; lastKnownFileType = audio.mp3; path = Apple/Resources/Click.mp3; sourceTree = SOURCE_ROOT;')
startupSound=add('startupSound', 'isa = PBXFileReference; lastKnownFileType = audio.wav; path = Apple/Resources/StartupSound.wav; sourceTree = SOURCE_ROOT;')
legalRefs=[clickSound, startupSound]
for name in ['COPYING','SOURCE.txt','lame-3.100-source.tar.gz']:
 legalRefs.append(add('lame:'+name, f'isa = PBXFileReference; lastKnownFileType = file; path = {q("Core/ThirdParty/Lame/"+name)}; sourceTree = SOURCE_ROOT;'))
legalRefs.append(add("tinySoundFontLicense", 'isa = PBXFileReference; lastKnownFileType = text; path = "Core/ThirdParty/TinySoundFont/TinySoundFont-LICENSE.txt"; sourceTree = SOURCE_ROOT;'))
legalRefs.append(add("ebur128License", 'isa = PBXFileReference; lastKnownFileType = text; path = "Core/ThirdParty/EBUR128/EBUR128-LICENSE.txt"; sourceTree = SOURCE_ROOT;'))
for name in ['VST3-LICENSE.txt','VST3-SOURCE.txt']:
 legalRefs.append(add('vst3:'+name, f'isa = PBXFileReference; lastKnownFileType = text; path = {q("Core/ThirdParty/VST3/"+name)}; sourceTree = SOURCE_ROOT;'))
decoder=add('audioDecoder', 'isa = PBXFileReference; lastKnownFileType = "compiled.mach-o.executable"; path = Apple/MediaDecoder/CatLiveAudioDecoder; sourceTree = SOURCE_ROOT;')
decoderResources=[('decoderLicense','Windows/ThirdParty/FFmpeg/COPYING.LGPLv2.1'),('decoderSource','Apple/MediaDecoder/ffmpeg-8.1.2.tar.xz'),('decoderBuildScript','scripts/build-macos-audio-decoder.sh')]
macLegalRefs=[add(key,f'isa = PBXFileReference; lastKnownFileType = file; path = {q(path)}; sourceTree = SOURCE_ROOT;') for key,path in decoderResources]
for name in ['LICENSE-stretch.txt','LICENSE-linear.txt']:
 macLegalRefs.append(add('signalsmith:'+name, f'isa = PBXFileReference; lastKnownFileType = text; path = {q("Windows/ThirdParty/Signalsmith/"+name)}; sourceTree = SOURCE_ROOT;'))
smkFirmware=add('smkFirmware', 'isa = PBXFileReference; lastKnownFileType = folder; path = Resources/SMK37; sourceTree = SOURCE_ROOT;')
smkTools=add('smkTools', 'isa = PBXFileReference; lastKnownFileType = folder; path = Apple/Resources/SMK37Tools; sourceTree = SOURCE_ROOT;')
nativeAssets=[add('catliveAsset:'+name, f'isa = PBXFileReference; lastKnownFileType = folder; path = Resources/{name}; sourceTree = SOURCE_ROOT;') for name in ['NativeSamples','TrackIcons','ControlIcons','MIDIChords','Fonts/Inter','ConvolutionIR']]
toolbarSymbols=add('desktopToolbarSymbols', 'isa = PBXFileReference; lastKnownFileType = text; path = Resources/DesktopToolbarSymbols.def; sourceTree = SOURCE_ROOT;')
nativeAssets.append(toolbarSymbols)
stemWorker=add('stemWorker', 'isa = PBXFileReference; lastKnownFileType = folder; path = Apple/Resources/StemSeparation; sourceTree = SOURCE_ROOT;')
stemRuntime=add('stemRuntime', 'isa = PBXFileReference; lastKnownFileType = folder; path = build/StemSeparationRuntime; sourceTree = SOURCE_ROOT;')
stemModel=add('stemCoreMLModel', 'isa = PBXFileReference; lastKnownFileType = folder.mlpackage; path = Apple/Resources/CatStemHTDemucs6.mlpackage; sourceTree = SOURCE_ROOT;')
stemModelLicense=add('stemCoreMLLicense', 'isa = PBXFileReference; lastKnownFileType = text; path = Apple/Resources/CatStemModel-LICENSE.txt; sourceTree = SOURCE_ROOT;')
stemFrameworks=[add('framework:'+name, f'isa = PBXFileReference; lastKnownFileType = wrapper.framework; path = System/Library/Frameworks/{name}.framework; sourceTree = SDKROOT;') for name in ['CoreML','Accelerate']]
products=[];targets=[];attributes=[]
for platform,label,bundle in [('macosx','macOS','com.hookdeveloper.jaraslive.mac'),('iphoneos','iPadOS','com.hookdeveloper.jaraslive')]:
 key='target:'+label;tid=uid(key)
 product=add('product:'+label,f'isa = PBXFileReference; explicitFileType = wrapper.application; path = "CatLive.app"; sourceTree = BUILT_PRODUCTS_DIR;');products.append(product)
 builds=[]
 for rel,ref in refs.items():
  if Path(rel).suffix in ['.swift','.cpp','.mm','.c']:
   # The realtime DSP/FFT must keep its production performance in Debug too.
   # Application code remains debuggable; this does not enable fast-math.
   dspFlags=' settings = {COMPILER_FLAGS = "-O3";};' if rel=='Apple/Bridge/JarasEffects.mm' else ''
   builds.append(add('build:'+label+rel,f'isa = PBXBuildFile; fileRef = {ref};'+dspFlags))
 if platform=='iphoneos': builds.append(add('stemCoreMLBuild:'+label, f'isa = PBXBuildFile; fileRef = {stemModel};'))
 sources=add('sources:'+label,f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = {arr(builds)}; runOnlyForDeploymentPostprocessing = 0;')
 frameworkBuilds=[add('frameworkBuild:'+label+ref, f'isa = PBXBuildFile; fileRef = {ref};') for ref in stemFrameworks] if platform=='iphoneos' else []
 frameworks=add('frameworks:'+label,f'isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = {arr(frameworkBuilds)}; runOnlyForDeploymentPostprocessing = 0;')
 nativeAssetBuilds=[add('catliveAssetBuild:'+label+ref, f'isa = PBXBuildFile; fileRef = {ref};') for ref in nativeAssets]
 assetBuild=add('assetBuild:'+label,f'isa = PBXBuildFile; fileRef = {assets};')
 localizedBuild=add('localizedBuild:'+label,f'isa = PBXBuildFile; fileRef = {localization};')
 legalBuilds=[add('legalBuild:'+label+ref,f'isa = PBXBuildFile; fileRef = {ref};') for ref in legalRefs + (macLegalRefs if platform=='macosx' else [])]
 if platform=='macosx': legalBuilds += [add('stemBuild:'+ref, f'isa = PBXBuildFile; fileRef = {ref};') for ref in [stemWorker,stemRuntime,smkFirmware,smkTools]]
 if platform=='iphoneos': legalBuilds.append(add('stemCoreMLLicenseBuild:'+label, f'isa = PBXBuildFile; fileRef = {stemModelLicense};'))
 iconBuilds=[add('iconBuild:'+label,f'isa = PBXBuildFile; fileRef = {icon};')] if platform=='macosx' else []
 resources=add('resources:'+label,f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = {arr([localizedBuild,assetBuild]+legalBuilds+iconBuilds+nativeAssetBuilds)}; runOnlyForDeploymentPostprocessing = 0;')
 configs=[]
 for config in ['Debug','Release']:
  settings={'PRODUCT_NAME':'CatLive','PRODUCT_BUNDLE_IDENTIFIER':bundle,'SDKROOT':platform,'SWIFT_VERSION':'5.0','CLANG_CXX_LANGUAGE_STANDARD':'c++17','CLANG_ENABLE_MODULES':'YES','CLANG_ENABLE_OBJC_ARC':'YES','SWIFT_OBJC_BRIDGING_HEADER':'Apple/Bridge/JarasLive-Bridging-Header.h','GENERATE_INFOPLIST_FILE':'YES','INFOPLIST_KEY_CFBundleDisplayName':'CatLive','MARKETING_VERSION':'2.14' if platform=='macosx' else '2.06','CURRENT_PROJECT_VERSION':'1492','CODE_SIGN_STYLE':'Automatic','DEVELOPMENT_TEAM':'573QZX9H7Y','SWIFT_OPTIMIZATION_LEVEL':'-Onone' if config=='Debug' else '-O','GCC_OPTIMIZATION_LEVEL':'0' if config=='Debug' else '3','ENABLE_USER_SCRIPT_SANDBOXING':'YES','HEADER_SEARCH_PATHS':'$(SRCROOT)/Core $(SRCROOT)/Core/ThirdParty/Lame $(SRCROOT)/Core/ThirdParty/VST3','GCC_PREPROCESSOR_DEFINITIONS':'$(inherited) HAVE_CONFIG_H=1','ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS':'NO'}
  if platform=='macosx': settings.update({'STRINGS_FILE_OUTPUT_ENCODING':'binary','MACOSX_DEPLOYMENT_TARGET':'12.0','INFOPLIST_KEY_LSApplicationCategoryType':'public.app-category.music','ENABLE_APP_SANDBOX':'NO','GENERATE_INFOPLIST_FILE':'NO','INFOPLIST_FILE':'Apple/Info-mac.plist','COMBINE_HIDPI_IMAGES':'YES','ASSETCATALOG_COMPILER_APPICON_NAME':'CatLiveIcon'})
  else: settings.update({'ASSETCATALOG_COMPILER_APPICON_NAME':'CatLivePadIcon','IPHONEOS_DEPLOYMENT_TARGET':'16.0','TARGETED_DEVICE_FAMILY':'1,2','SUPPORTED_PLATFORMS':'iphoneos iphonesimulator','INFOPLIST_KEY_UILaunchScreen_Generation':'YES','INFOPLIST_KEY_UIApplicationSceneManifest_Generation':'YES','INFOPLIST_KEY_UIRequiresFullScreen':'YES','INFOPLIST_FILE':'Apple/Info-iPad.plist'})
  configs.append(add('config:'+label+config,'isa = XCBuildConfiguration; name = '+config+'; buildSettings = {'+''.join(k+' = '+q(v)+';' for k,v in settings.items())+'};'))
 configList=add('configs:'+label,f'isa = XCConfigurationList; buildConfigurations = {arr(configs)}; defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
 phases=[sources,frameworks,resources]
 if platform=='macosx':
  decoderBuild=add('copyAudioDecoder','isa = PBXBuildFile; fileRef = '+decoder+'; settings = {ATTRIBUTES = (CodeSignOnCopy);};')
  phases.append(add('copyAudioDecoderPhase',f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; dstPath = ""; dstSubfolderSpec = 6; files = {arr([decoderBuild])}; name = "Copy Audio Decoder"; runOnlyForDeploymentPostprocessing = 0;'))
 add(key,f'isa = PBXNativeTarget; buildConfigurationList = {configList}; buildPhases = {arr(phases)}; buildRules = (); dependencies = (); name = "CatLive {label}"; productName = "CatLive"; productReference = {product}; productType = "com.apple.product-type.application";')
 targets.append(tid);attributes.append(f'{tid} = {{CreatedOnToolsVersion = 16.0; DevelopmentTeam = 573QZX9H7Y; ProvisioningStyle = Automatic; }};')
productGroup=add('products',f'isa = PBXGroup; children = {arr(products)}; name = Products; sourceTree = "<group>";')
def folderGroup(folder):
 prefix=folder+'/'
 children=[]
 subfolders=sorted({str(Path(rel).parent) for rel in refs if rel.startswith(prefix) and str(Path(rel).parent)!=folder})
 direct=sorted({folder+'/'+rest[len(prefix):].split('/')[0] for rest in subfolders})
 for child in direct: children.append(folderGroup(child))
 children += [ref for rel,ref in refs.items() if str(Path(rel).parent)==folder]
 if folder=='Apple': children += [localization,assets,icon,toolbarSymbols,stemModel,stemModelLicense]+stemFrameworks
 return add('group:'+folder,f'isa = PBXGroup; children = {arr(children)}; name = {q(Path(folder).name)}; sourceTree = "<group>";')
group=add('root',f'isa = PBXGroup; children = {arr([folderGroup(folder) for folder in ["Core","Application","Apple"]]+[productGroup])}; sourceTree = "<group>";')

projectConfigs=[add('project:'+c,f'isa = XCBuildConfiguration; name = {c}; buildSettings = {{}};') for c in ['Debug','Release']]
projectConfig=add('projectConfigs',f'isa = XCConfigurationList; buildConfigurations = {arr(projectConfigs)}; defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
project=add('project',f'isa = PBXProject; attributes = {{LastUpgradeCheck = 1600; TargetAttributes = {{'+''.join(attributes)+f'}}; }}; buildConfigurationList = {projectConfig}; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en,"pt-BR",Base); mainGroup = {group}; productRefGroup = {productGroup}; projectDirPath = ""; projectRoot = ""; targets = {arr(targets)};')
dir=root/'CatLive.xcodeproj';dir.mkdir(exist_ok=True)
(dir/'project.pbxproj').write_text('// !$*UTF8*$!\n{archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n'+ '\n'.join(k+' = {'+v+'};' for k,v in objects.items())+'\n}; rootObject = '+project+'; }\n')
schemes=dir/'xcshareddata/xcschemes';schemes.mkdir(parents=True,exist_ok=True)
for label,tid in zip(['macOS','iPadOS'],targets):
 reference=f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{tid}" BuildableName="CatLive.app" BlueprintName="CatLive {label}" ReferencedContainer="container:CatLive.xcodeproj"/>'
 (schemes/f'CatLive {label}.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?><Scheme LastUpgradeVersion="1600" version="1.3"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{reference}</BuildActionEntry></BuildActionEntries></BuildAction><TestAction buildConfiguration="Debug"/><LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{reference}</BuildableProductRunnable></LaunchAction><ProfileAction buildConfiguration="Release"/><AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/></Scheme>''')
print(dir)
