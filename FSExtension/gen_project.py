#!/usr/bin/env python3
"""Writes MTPFS.xcodeproj: a stand-in host app that embeds the FSKit extension (ExtensionKit).

build-app.sh archives it with Developer ID and copies MTPFS.appex into MTP Browser.app.

Run from this folder:  python3 gen_project.py
"""
import itertools
import os

TEAM = "T998ZQDGUB"
HOST_ID = "com.chowonki.MTPBrowser"
EXT_ID = "com.chowonki.MTPBrowser.mtpfs"

_c = itertools.count(1)
def nid():
    return "A1B2C3D4E5F6%012X" % next(_c)

ids = {k: nid() for k in """proj main_grp prod_grp host_grp ext_grp
host_main_ref host_plist_ref ext_src_ref ext_plist_ref ext_ent_ref host_app_ref ext_appex_ref
host_main_bf ext_src_bf embed_bf
host_tgt ext_tgt host_src_ph host_fw_ph host_res_ph host_embed_ph ext_src_ph ext_fw_ph ext_res_ph
dep proxy proj_cfgs proj_dbg proj_rel host_cfgs host_dbg host_rel ext_cfgs ext_dbg ext_rel""".split()}


def common(debug):
    return f"""				ALWAYS_SEARCH_USER_PATHS = NO;
				CLANG_ENABLE_MODULES = YES;
				CODE_SIGN_STYLE = Automatic;
				DEVELOPMENT_TEAM = {TEAM};
				ENABLE_HARDENED_RUNTIME = YES;
				MACOSX_DEPLOYMENT_TARGET = 26.0;
				SDKROOT = macosx;
				SWIFT_VERSION = 5.0;
				ONLY_ACTIVE_ARCH = YES;
				SWIFT_OPTIMIZATION_LEVEL = "{'-Onone' if debug else '-O'}";
				DEBUG_INFORMATION_FORMAT = dwarf;"""


def cfg(i, name, body):
    return f"""		{i} /* {name} */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{body}
			}};
			name = {name};
		}};
"""


host_bs = f"""				INFOPLIST_FILE = Host/Info.plist;
				CODE_SIGN_ENTITLEMENTS = Host/Host.entitlements;
				PRODUCT_BUNDLE_IDENTIFIER = {HOST_ID};
				PRODUCT_NAME = MTPFSHost;
				LD_RUNPATH_SEARCH_PATHS = "@executable_path/../Frameworks";"""
ext_bs = f"""				INFOPLIST_FILE = Ext/Info.plist;
				PRODUCT_BUNDLE_IDENTIFIER = {EXT_ID};
				PRODUCT_NAME = MTPFS;
				CODE_SIGN_ENTITLEMENTS = Ext/Ext.entitlements;
				SKIP_INSTALL = YES;
				LD_RUNPATH_SEARCH_PATHS = "@executable_path/../Frameworks @executable_path/../../../../Frameworks";"""

i = ids
pbx = f"""// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{
	}};
	objectVersion = 56;
	objects = {{

		{i['host_main_bf']} = {{isa = PBXBuildFile; fileRef = {i['host_main_ref']}; }};
		{i['ext_src_bf']} = {{isa = PBXBuildFile; fileRef = {i['ext_src_ref']}; }};
		{i['embed_bf']} = {{isa = PBXBuildFile; fileRef = {i['ext_appex_ref']}; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, ); }}; }};

		{i['proxy']} = {{isa = PBXContainerItemProxy; containerPortal = {i['proj']}; proxyType = 1; remoteGlobalIDString = {i['ext_tgt']}; remoteInfo = MTPFS; }};

		{i['host_embed_ph']} = {{
			isa = PBXCopyFilesBuildPhase;
			buildActionMask = 2147483647;
			dstPath = "$(EXTENSIONS_FOLDER_PATH)";
			dstSubfolderSpec = 16;
			files = ( {i['embed_bf']}, );
			name = "Embed ExtensionKit Extensions";
			runOnlyForDeploymentPostprocessing = 0;
		}};

		{i['host_main_ref']} = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = main.swift; sourceTree = "<group>"; }};
		{i['host_plist_ref']} = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; }};
		{i['ext_src_ref']} = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = MTPFS.swift; sourceTree = "<group>"; }};
		{i['ext_plist_ref']} = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; }};
		{i['ext_ent_ref']} = {{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = Ext.entitlements; sourceTree = "<group>"; }};
		{i['host_app_ref']} = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = MTPFSHost.app; sourceTree = BUILT_PRODUCTS_DIR; }};
		{i['ext_appex_ref']} = {{isa = PBXFileReference; explicitFileType = "wrapper.extensionkit-extension"; includeInIndex = 0; path = MTPFS.appex; sourceTree = BUILT_PRODUCTS_DIR; }};

		{i['host_fw_ph']} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = ( ); runOnlyForDeploymentPostprocessing = 0; }};
		{i['ext_fw_ph']} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = ( ); runOnlyForDeploymentPostprocessing = 0; }};

		{i['main_grp']} = {{isa = PBXGroup; children = ( {i['host_grp']}, {i['ext_grp']}, {i['prod_grp']}, ); sourceTree = "<group>"; }};
		{i['prod_grp']} = {{isa = PBXGroup; children = ( {i['host_app_ref']}, {i['ext_appex_ref']}, ); name = Products; sourceTree = "<group>"; }};
		{i['host_grp']} = {{isa = PBXGroup; children = ( {i['host_main_ref']}, {i['host_plist_ref']}, ); path = Host; sourceTree = "<group>"; }};
		{i['ext_grp']} = {{isa = PBXGroup; children = ( {i['ext_src_ref']}, {i['ext_plist_ref']}, {i['ext_ent_ref']}, ); path = Ext; sourceTree = "<group>"; }};

		{i['host_tgt']} = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {i['host_cfgs']};
			buildPhases = ( {i['host_src_ph']}, {i['host_fw_ph']}, {i['host_res_ph']}, {i['host_embed_ph']}, );
			buildRules = ( );
			dependencies = ( {i['dep']}, );
			name = MTPFSHost;
			productName = MTPFSHost;
			productReference = {i['host_app_ref']};
			productType = "com.apple.product-type.application";
		}};
		{i['ext_tgt']} = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {i['ext_cfgs']};
			buildPhases = ( {i['ext_src_ph']}, {i['ext_fw_ph']}, {i['ext_res_ph']}, );
			buildRules = ( );
			dependencies = ( );
			name = MTPFS;
			productName = MTPFS;
			productReference = {i['ext_appex_ref']};
			productType = "com.apple.product-type.extensionkit-extension";
		}};

		{i['proj']} = {{
			isa = PBXProject;
			attributes = {{ BuildIndependentTargetsInParallel = 1; LastSwiftUpdateCheck = 2700; LastUpgradeCheck = 2700; }};
			buildConfigurationList = {i['proj_cfgs']};
			compatibilityVersion = "Xcode 14.0";
			developmentRegion = ko;
			hasScannedForEncodings = 0;
			knownRegions = ( en, ko, Base, );
			mainGroup = {i['main_grp']};
			productRefGroup = {i['prod_grp']};
			projectDirPath = "";
			projectRoot = "";
			targets = ( {i['host_tgt']}, {i['ext_tgt']}, );
		}};

		{i['host_res_ph']} = {{isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ( ); runOnlyForDeploymentPostprocessing = 0; }};
		{i['ext_res_ph']} = {{isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ( ); runOnlyForDeploymentPostprocessing = 0; }};
		{i['host_src_ph']} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ( {i['host_main_bf']}, ); runOnlyForDeploymentPostprocessing = 0; }};
		{i['ext_src_ph']} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ( {i['ext_src_bf']}, ); runOnlyForDeploymentPostprocessing = 0; }};
		{i['dep']} = {{isa = PBXTargetDependency; target = {i['ext_tgt']}; targetProxy = {i['proxy']}; }};

{cfg(i['proj_dbg'], 'Debug', common(True))}{cfg(i['proj_rel'], 'Release', common(False))}{cfg(i['host_dbg'], 'Debug', host_bs)}{cfg(i['host_rel'], 'Release', host_bs)}{cfg(i['ext_dbg'], 'Debug', ext_bs)}{cfg(i['ext_rel'], 'Release', ext_bs)}
		{i['proj_cfgs']} = {{isa = XCConfigurationList; buildConfigurations = ( {i['proj_dbg']}, {i['proj_rel']}, ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }};
		{i['host_cfgs']} = {{isa = XCConfigurationList; buildConfigurations = ( {i['host_dbg']}, {i['host_rel']}, ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }};
		{i['ext_cfgs']} = {{isa = XCConfigurationList; buildConfigurations = ( {i['ext_dbg']}, {i['ext_rel']}, ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }};
	}};
	rootObject = {i['proj']};
}}
"""

here = os.path.dirname(os.path.abspath(__file__))
os.makedirs(os.path.join(here, "MTPFS.xcodeproj"), exist_ok=True)
with open(os.path.join(here, "MTPFS.xcodeproj", "project.pbxproj"), "w") as f:
    f.write(pbx)
print("wrote MTPFS.xcodeproj")
