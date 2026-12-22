#!/usr/bin/env python3
"""生成 CarMixCarLife.xcodeproj。CarMix 自己的界面 + 引入的 CarLife/CarPlay 引擎源码。

The project references the Swift sources directly, so editing a file and
rebuilding in Xcode needs no regeneration step.
"""

from __future__ import annotations

import hashlib
import os
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
PROJECT = "CarMixCarLife"
BUNDLE_ID = os.environ.get("BUNDLE_ID", "com.carmix.carlife")
DEVELOPMENT_TEAM = os.environ.get("DEVELOPMENT_TEAM", "")
MARKETING_VERSION = os.environ.get("MARKETING_VERSION", "1.0.0")
BUILD_NUMBER = os.environ.get("CURRENT_PROJECT_VERSION", "1")
DEPLOYMENT_TARGET = "17.0"


def ident(seed: str) -> str:
    """A stable 24 hex digit identifier derived from `seed`."""
    return hashlib.sha256(seed.encode()).hexdigest()[:24].upper()


def swift_sources() -> list[pathlib.Path]:
    paths: list[pathlib.Path] = []
    for folder in ("Vendor", "App"):
        paths.extend(sorted(p for p in (ROOT / folder).rglob("*") if p.suffix in (".swift", ".m", ".c")))
    return paths


def build_settings() -> str:
    return f"""				buildSettings = {{
					ALWAYS_SEARCH_USER_PATHS = NO;
					ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
					CLANG_ENABLE_MODULES = YES;
					CLANG_ENABLE_OBJC_ARC = YES;
					CODE_SIGN_ENTITLEMENTS = App/CarMixCarLife.entitlements;
					CODE_SIGN_STYLE = Automatic;
					CURRENT_PROJECT_VERSION = {BUILD_NUMBER};
					DEVELOPMENT_TEAM = "{DEVELOPMENT_TEAM}";
					ENABLE_USER_SCRIPT_SANDBOXING = NO;
					GENERATE_INFOPLIST_FILE = NO;
					INFOPLIST_FILE = App/Info.plist;
					IPHONEOS_DEPLOYMENT_TARGET = {DEPLOYMENT_TARGET};
					LD_RUNPATH_SEARCH_PATHS = (
						"$(inherited)",
						"@executable_path/Frameworks",
					);
					MARKETING_VERSION = {MARKETING_VERSION};
					PRODUCT_BUNDLE_IDENTIFIER = {BUNDLE_ID};
					PRODUCT_NAME = "$(TARGET_NAME)";
					SDKROOT = iphoneos;
					SWIFT_EMIT_LOC_STRINGS = NO;
					SWIFT_OBJC_BRIDGING_HEADER = "App/LocalCarPlay-Bridging.h";
                    HEADER_SEARCH_PATHS = "$(SRCROOT)/Vendor/LocalCarPlay/Crypto";
                    SWIFT_VERSION = 5.0;
					TARGETED_DEVICE_FAMILY = "1";
				}};
"""



SCHEME = """<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1620" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            <BuildableReference
               BuildableIdentifier="primary"
               BlueprintIdentifier="{target_id}"
               BuildableName="{project}.app"
               BlueprintName="{project}"
               ReferencedContainer="container:{project}.xcodeproj"/>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"/>
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         <BuildableReference
            BuildableIdentifier="primary"
            BlueprintIdentifier="{target_id}"
            BuildableName="{project}.app"
            BlueprintName="{project}"
            ReferencedContainer="container:{project}.xcodeproj"/>
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"/>
   <AnalyzeAction buildConfiguration="Debug"/>
   <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
"""

def generate() -> str:
    sources = swift_sources()
    if not sources:
        raise SystemExit("no Swift sources found")

    file_refs = []
    build_files = []
    for path in sources:
        rel = path.relative_to(ROOT).as_posix()
        file_id = ident("file:" + rel)
        build_id = ident("build:" + rel)
        file_refs.append(
            f'\t\t{file_id} /* {path.name} */ = {{isa = PBXFileReference; '
            f'lastKnownFileType = {"sourcecode.swift" if path.suffix == ".swift" else "sourcecode.c.objc" if path.suffix == ".m" else "sourcecode.c.c"}; path = "{rel}"; '
            f"sourceTree = \"<group>\"; }};"
        )
        build_files.append(
            f"\t\t{build_id} /* {path.name} in Sources */ = {{isa = PBXBuildFile; "
            f"fileRef = {file_id} /* {path.name} */; }};"
        )

    resources = [ROOT / "App/Assets.xcassets"]
    resources += sorted(p for d in ("App/LocalIdentity", "ThirdParty") for p in (ROOT / d).rglob("*") if p.is_file() and p.name not in ("LICENSE", "UPSTREAM.json"))
    resources += [ROOT / "LICENSE"]
    for path in resources:
        rel = path.relative_to(ROOT).as_posix()
        file_id, build_id = ident("file:" + rel), ident("build:" + rel)
        file_type = "folder.assetcatalog" if path.suffix == ".xcassets" else "file"
        file_refs.append(f'\t\t{file_id} = {{isa = PBXFileReference; lastKnownFileType = {file_type}; path = "{rel}"; sourceTree = "<group>"; }};')
        build_files.append(f'\t\t{build_id} = {{isa = PBXBuildFile; fileRef = {file_id}; }};')
    resource_phase = "\n".join(f'\t\t\t\t{ident("build:" + p.relative_to(ROOT).as_posix())},' for p in resources)
    file_ids = [ident("file:" + p.relative_to(ROOT).as_posix()) for p in sources]
    build_ids = [ident("build:" + p.relative_to(ROOT).as_posix()) for p in sources]
    source_names = [p.name for p in sources]

    group_children = "\n".join(
        f"\t\t\t\t{file_ids[i]} /* {source_names[i]} */," for i in range(len(sources))
    )
    group_children += "\n" + "\n".join(f'\t\t\t\t{ident("file:" + p.relative_to(ROOT).as_posix())},' for p in resources)
    sources_phase = "\n".join(
        f"\t\t\t\t{build_ids[i]} /* {source_names[i]} in Sources */,"
        for i in range(len(sources))
    )
    file_ref_block = "\n".join(file_refs)
    build_file_block = "\n".join(build_files)

    project_id = ident("project")
    target_id = ident("target")
    product_id = ident("product")
    main_group = ident("group:main")
    sources_group = ident("group:sources")
    sources_phase_id = ident("phase:sources")
    frameworks_phase_id = ident("phase:frameworks")
    resources_phase_id = ident("phase:resources")
    target_config_list = ident("configlist:target")
    project_config_list = ident("configlist:project")
    target_debug = ident("config:target:debug")
    target_release = ident("config:target:release")
    project_debug = ident("config:project:debug")
    project_release = ident("config:project:release")

    settings = build_settings()

    return f"""// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{
	}};
	objectVersion = 56;
	objects = {{

/* Begin PBXBuildFile section */
{build_file_block}
/* End PBXBuildFile section */

/* Begin PBXFileReference section */
		{product_id} /* {PROJECT}.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = "{PROJECT}.app"; sourceTree = BUILT_PRODUCTS_DIR; }};
{file_ref_block}
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
		{frameworks_phase_id} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
		{main_group} = {{
			isa = PBXGroup;
			children = (
				{sources_group} /* Sources */,
				{product_id} /* {PROJECT}.app */,
			);
			sourceTree = "<group>";
		}};
		{sources_group} /* Sources */ = {{
			isa = PBXGroup;
			children = (
{group_children}
			);
			path = ".";
			sourceTree = "<group>";
		}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
		{target_id} /* {PROJECT} */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {target_config_list} /* Build configuration list for PBXNativeTarget "{PROJECT}" */;
			buildPhases = (
				{sources_phase_id} /* Sources */,
				{frameworks_phase_id} /* Frameworks */,
				{resources_phase_id} /* Resources */,
			);
			buildRules = (
			);
			dependencies = (
			);
			name = {PROJECT};
			productName = {PROJECT};
			productReference = {product_id} /* {PROJECT}.app */;
			productType = "com.apple.product-type.application";
		}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
		{project_id} /* Project object */ = {{
			isa = PBXProject;
			attributes = {{
				BuildIndependentTargetsInParallel = 1;
				LastSwiftUpdateCheck = 1620;
				LastUpgradeCheck = 1620;
				TargetAttributes = {{
					{target_id} = {{
						CreatedOnToolsVersion = 16.2;
					}};
				}};
			}};
			buildConfigurationList = {project_config_list} /* Build configuration list for PBXProject "{PROJECT}" */;
			compatibilityVersion = "Xcode 14.0";
			developmentRegion = "zh-Hans";
			hasScannedForEncodings = 0;
			knownRegions = (
				"zh-Hans",
				en,
				Base,
			);
			mainGroup = {main_group};
			productRefGroup = {main_group};
			projectDirPath = "";
			projectRoot = "";
			targets = (
				{target_id} /* {PROJECT} */,
			);
		}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
		{resources_phase_id} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
{resource_phase}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
		{sources_phase_id} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
{sources_phase}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXSourcesBuildPhase section */

/* Begin XCBuildConfiguration section */
		{project_debug} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_ENABLE_OBJC_ARC = YES;
				CLANG_ENABLE_OBJC_WEAK = YES;
				COPY_PHASE_STRIP = NO;
				DEBUG_INFORMATION_FORMAT = dwarf;
				ENABLE_STRICT_OBJC_MSGSEND = YES;
				ENABLE_TESTABILITY = YES;
				GCC_DYNAMIC_NO_PIC = NO;
				GCC_NO_COMMON_BLOCKS = YES;
				GCC_OPTIMIZATION_LEVEL = 0;
				GCC_PREPROCESSOR_DEFINITIONS = (
					"DEBUG=1",
					"$(inherited)",
				);
				IPHONEOS_DEPLOYMENT_TARGET = {DEPLOYMENT_TARGET};
				MTL_ENABLE_DEBUG_INFO = INCLUDE_SOURCE;
				ONLY_ACTIVE_ARCH = YES;
				SDKROOT = iphoneos;
				SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG;
				SWIFT_OPTIMIZATION_LEVEL = "-Onone";
				SWIFT_VERSION = 5.0;
			}};
			name = Debug;
		}};
		{project_release} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_ENABLE_OBJC_ARC = YES;
				CLANG_ENABLE_OBJC_WEAK = YES;
				COPY_PHASE_STRIP = NO;
				DEBUG_INFORMATION_FORMAT = "dwarf-with-dsym";
				ENABLE_NS_ASSERTIONS = NO;
				ENABLE_STRICT_OBJC_MSGSEND = YES;
				GCC_NO_COMMON_BLOCKS = YES;
				IPHONEOS_DEPLOYMENT_TARGET = {DEPLOYMENT_TARGET};
				MTL_ENABLE_DEBUG_INFO = NO;
				SDKROOT = iphoneos;
				SWIFT_COMPILATION_MODE = wholemodule;
				SWIFT_OPTIMIZATION_LEVEL = "-O";
				SWIFT_VERSION = 5.0;
				VALIDATE_PRODUCT = YES;
			}};
			name = Release;
		}};
		{target_debug} /* Debug */ = {{
			isa = XCBuildConfiguration;
{settings}			name = Debug;
		}};
		{target_release} /* Release */ = {{
			isa = XCBuildConfiguration;
{settings}			name = Release;
		}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
		{project_config_list} /* Build configuration list for PBXProject "{PROJECT}" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{project_debug} /* Debug */,
				{project_release} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{target_config_list} /* Build configuration list for PBXNativeTarget "{PROJECT}" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{target_debug} /* Debug */,
				{target_release} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
/* End XCConfigurationList section */
	}};
	rootObject = {project_id} /* Project object */;
}}
"""


def main() -> int:
    out = ROOT / f"{PROJECT}.xcodeproj"
    out.mkdir(parents=True, exist_ok=True)
    (out / "project.pbxproj").write_text(generate(), encoding="utf-8")
    schemes = out / "xcshareddata" / "xcschemes"
    schemes.mkdir(parents=True, exist_ok=True)
    (schemes / f"{PROJECT}.xcscheme").write_text(
        SCHEME.format(target_id=ident("target"), project=PROJECT), encoding="utf-8"
    )
    print(f"wrote {out / 'project.pbxproj'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
