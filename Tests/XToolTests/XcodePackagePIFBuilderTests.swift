import XCLIUtils
import CustomDump
import Dependencies
import DependenciesTestSupport
import Foundation
import Subprocess
import SwiftBuild
import Testing
import XcodeProjects
import XPIF
import XSwiftPM
import XUtils
@testable import XcodePIFConversion
@testable import XToolSupport

struct XcodePackagePIFBuilderTests {
    // TODO: needs an installed Darwin SDK on Linux
    #if os(macOS)
    @Test(.requiresXcode, .dependencies { $0.out.write = { _, _, _ in } })
    func resolvesPackagesDiscoveredInSynchronizedFolders() async throws {
        let fixtures = fixtureURL("Projects")
        let project = try XcodeProject(url: fixtures.appending(path: "DiscoveredPackages.xcodeproj"))
        #expect(project.project.packages.isEmpty)
        let builder = try XcodePIFBuilder(project: project)
        #expect(builder.packageReferences.count == 1)
        let loaded = try #require(builder.projects.values.first)
        #expect(!loaded.references.contains { $0.url?.lastPathComponent == "Account.swift" })
        let temporary = try TemporaryDirectory(name: "DiscoveredPackages")
        let packages = try await XcodePackagePIFBuilder(builder: builder, rootDirectory: temporary.url).build()
        let workspace = try builder.build(packageProjects: packages)
        let account = try #require(packages.flatMap(\.targets).first { $0.common.name == "Account-product" })
        #expect(workspace.projects[0].targets[0].common.dependencies.contains { $0.targetId == account.id })

        // An explicit declaration retains its traits and is not duplicated by discovery.
        var declared = project
        declared.project.packages = [.init(location: .local(.init(path: "Modules/Account")), traits: ["Feature"])]
        let references = try XcodePIFBuilder(project: declared).packageReferences
        #expect(references.count == 1)
        #expect(references[0].package.traits == ["Feature"])
        #expect(references[0].isRoot)
    }
    #endif

    @Test(arguments: [
        (XCSchema.SwiftPackageVersionConstraint.revision("abc123"), SwiftPMDependency.Requirement.revision("abc123")),
        (.branch("feature/main"), .branch("feature/main")),
        (.version("1.2.3"), .exact("1.2.3")),
        (.versionRange(min: "1.0.0", max: "2.0.0"), .range("1.0.0", "2.0.0")),
        (.upToNextMinorVersion("1.2.3"), .upToNextMinor(from: "1.2.3")),
        (.upToNextMajorVersion("1.2.3"), .upToNextMajor(from: "1.2.3")),
    ])
    func dependencyRequirements(
        constraint: XCSchema.SwiftPackageVersionConstraint,
        expected: SwiftPMDependency.Requirement
    ) throws {
        let dependencies = try XcodePackagePIFBuilder.dependencies(references: [remote(constraint)])
        expectNoDifference(dependencies, [
            .init(location: .remote(url: "https://example.com/Library.git", requirement: expected), traits: nil),
        ])
    }

    @Test func onlyAnExplicitlyEmptyListTurnsOffDefaultTraits() throws {
        func traits(_ references: [XcodePIFBuilder.PackageReference]) throws -> Set<String>? {
            let dependencies = try XcodePackagePIFBuilder.dependencies(references: references)
            #expect(dependencies.count == 1)
            return dependencies[0].traits
        }
        let unlisted = remote(.version("1.2.3"))
        var empty = unlisted
        empty.disablesTraits = true
        let listed = XcodePIFBuilder.PackageReference(sourceRoot: unlisted.sourceRoot, package: .init(
            location: unlisted.package.location, traits: ["A"]
        ))
        #expect(try traits([unlisted]) == nil)
        #expect(try traits([empty])?.isEmpty == true)
        #expect(try traits([listed]) == ["A"])
        for references in [[unlisted, empty], [empty, unlisted]] { #expect(try traits(references)?.isEmpty == true) }
        for references in [[unlisted, listed], [listed, unlisted]] { #expect(try traits(references) == ["A"]) }
        #expect(throws: Console.Error.self) { try traits([empty, listed]) }

        // Xcode always enables the defaults of packages in the navigator.
        var local = XcodePIFBuilder.PackageReference(
            sourceRoot: URL(filePath: "/tmp", directoryHint: .isDirectory),
            package: .init(location: .local(.init(path: "Library")), traits: []), disablesTraits: true
        )
        #expect(try traits([local])?.isEmpty == true)
        let nested = local
        local.isRoot = true
        #expect(try traits([nested, local]) == ["default"])
    }

    @Test func readsAndPreservesExplicitlyEmptyTraits() throws {
        let temporary = try TemporaryDirectory(name: "EmptyTraits")
        var project = try XcodeProject(url: fixtureURL("Projects").appending(path: "Packages.xcodeproj"))
            .withURL(temporary.url.appending(path: "App.xcodeproj")).withFormat(.pbxproj)
        let version = XCSchema.SwiftPackageVersionConstraint.version("1.2.3")
        func package(_ name: String, traits: [String] = []) -> XCSchema.SwiftPackage {
            .init(location: .remote(.init(
                repositoryURL: "https://example.com/\(name).git", versionConstraint: version
            )), traits: traits)
        }
        var target = project.project.targets[0].commonProperties
        target.packageProductTargetMembers = []
        project.project.targets = [.native(target)]
        project.project.packages += [
            package("Empty"), package("Listed", traits: ["A"]), package("Unlisted"),
            .init(location: .local(.init(path: "EmptyLocal")), traits: []),
        ]
        project.packagesWithoutTraits = ["https://example.com/Empty.git", "EmptyLocal"]
        try project.write()

        let contents = try String(contentsOf: project.url.appending(path: "project.pbxproj"), encoding: .utf8)
        #expect(contents.matches(of: /traits = \(\s*\);/).count == 2)
        let loaded = try XcodeProject(url: project.url)
        expectNoDifference(loaded.packagesWithoutTraits, project.packagesWithoutTraits)
        let references = try XcodePIFBuilder(project: loaded).packageReferences
        let dependencies = try XcodePackagePIFBuilder.dependencies(references: references)
        let traits = Dictionary(uniqueKeysWithValues: dependencies.map { dependency in
            switch dependency.location {
            case .local(let path): (URL(filePath: path).lastPathComponent, dependency.traits)
            case .remote(let url, _): (URL(filePath: url).lastPathComponent, dependency.traits)
            }
        })
        expectNoDifference(traits, [
            "Empty.git": [], "EmptyLocal": [], "Listed.git": ["A"], "LocalPackage": nil, "Unlisted.git": nil,
        ])
        // The xcproj format can't say this.
        #expect(throws: XcodeProject.Errors.self) { try loaded.withFormat(.xcproj).write() }
    }

    @Test func deduplicatesReferencesAndResolvesLocalPaths() throws {
        let root = URL(filePath: "/tmp/Projects", directoryHint: .isDirectory).resolvingSymlinksInPath()
        let first = XcodePIFBuilder.PackageReference(sourceRoot: root, package: .init(
            location: .local(.init(path: "Library")), traits: ["Z", "A"]
        ))
        let second = XcodePIFBuilder.PackageReference(sourceRoot: root.appending(path: "Nested"), package: .init(
            location: .local(.init(path: "../Library")), traits: ["A", "Z"]
        ))
        let dependencies = try XcodePackagePIFBuilder.dependencies(references: [first, second])
        expectNoDifference(dependencies, [
            .init(location: .local(path: root.appending(path: "Library").path), traits: ["A", "Z"]),
        ])
        let remote = remote(.version("1.2.3"))
        #expect(throws: Console.Error.self) { try XcodePackagePIFBuilder.dependencies(references: [first, remote]) }
        #expect(throws: Console.Error.self) {
            try XcodePackagePIFBuilder.dependencies(references: [remote, self.remote(.branch("main"))])
        }
        #expect(throws: Console.Error.self) { try XcodePackagePIFBuilder.dependencies(references: [self.remote(nil)]) }
    }

    @Test(.dependencies { $0.out.write = { _, _, _ in } }, arguments: [
        (nil, ["Extra"]), ([], []), (["Other"], ["Other"]), (["default", "Other"], ["Extra", "Other"]),
    ] as [(Set<String>?, Set<String>)])
    func resolvesDependenciesWithOnlyTheirEnabledTraits(traits: Set<String>?, expected: Set<String>) async throws {
        let temporary = try TemporaryDirectory(name: "Traits")
        let library = temporary.url.appending(path: "Library")
        for target in ["Library", "Extra", "Other"] {
            let sources = library.appending(path: "Sources/\(target)")
            try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
            try Data().write(to: sources.appending(path: "\(target).swift"))
        }
        try Data("""
        // swift-tools-version: 6.1
        import PackageDescription
        let package = Package(
            name: "Library",
            products: [.library(name: "Library", targets: ["Library"])],
            traits: [.default(enabledTraits: ["Extra"]), "Extra", "Other"],
            targets: [
                .target(name: "Library", dependencies: [
                    .target(name: "Extra", condition: .when(traits: ["Extra"])),
                    .target(name: "Other", condition: .when(traits: ["Other"])),
                ]),
                .target(name: "Extra"),
                .target(name: "Other"),
            ]
        )
        """.utf8).write(to: library.appending(path: "Package.swift"))
        let pif = try await SwiftPMPIFDumper().dump(
            dependencies: [.init(location: .local(path: library.path), traits: traits)],
            scratchDirectory: temporary.url.appending(path: "SourcePackages"),
            resolvedFile: temporary.url.appending(path: "Package.resolved"),
            configurationDirectory: temporary.url.appending(path: "configuration"),
            xcode: XcodePackageIntegration(rootPackagePaths: [], deviceFamilies: [], versionMaps: [:])
        )
        let targets = pif.workspace.projects.flatMap(\.targets)
        let target = try #require(targets.first { $0.id.value.hasPrefix("PACKAGE-TARGET:") && $0.common.name == "Library" })
        let dependencies = target.common.dependencies.compactMap { dependency in
            targets.first { $0.id == dependency.targetId }?.common.name
        }
        expectNoDifference(Set(dependencies), expected)
    }

    // TODO: needs an installed Darwin SDK on Linux
    #if os(macOS)
    @Test(.requiresXcode, .dependencies { $0.out.write = { _, _, _ in } })
    func buildsAppWithPackageResourcesAndTransitiveTarget() async throws {
        let temporary = try TemporaryDirectory(name: "PackageBuild")
        let fixtures = fixtureURL("Projects")
        #if os(macOS)
        let triple = "arm64-apple-ios-simulator"
        #else
        let triple = "arm64-apple-ios"
        #endif
        let description = try await XToolProject.testXcode(fixtures.appending(path: "Packages.xcodeproj"))
            .describe(configuration: .debug, triple: triple)
        let package = try #require(description.basePIF.workspace.projects.first { $0.id == "PACKAGE:localpackage" })
        #expect(package.targets.contains { $0.common.name == "Helper" })
        #expect(!package.targets.contains { $0.common.name.contains("Tests") })
        let coordinator = try await BuildCoordinator(description: description)
        do {
            var request = await coordinator.buildRequest
            let guid = try await coordinator.mainProductGUID()
            request.configuredTargets = [SWBConfiguredTarget(guid: guid)]
            request.parameters.overrides.synthesized?.set(value: "NO", for: "CODE_SIGNING_ALLOWED")
            request.parameters.overrides.synthesized?.set(value: "NO", for: "COMPILER_INDEX_STORE_ENABLE")
            let derived = temporary.url.appending(path: "DerivedData")
            request.parameters.arenaInfo = SWBArenaInfo(
                derivedDataPath: derived.path, buildProductsPath: derived.appending(path: "Products").path,
                buildIntermediatesPath: derived.appending(path: "Intermediates").path, pchPath: derived.path,
                indexRegularBuildProductsPath: nil, indexRegularBuildIntermediatesPath: nil,
                indexPCHPath: derived.path, indexDataStoreFolderPath: nil, indexEnableDataStore: false
            )
            let manager = await coordinator.sessionManager
            let output = URL(filePath: try await manager.session.evaluateMacroAsString(
                "TARGET_BUILD_DIR", level: .target(guid),
                buildParameters: request.parameters, overrides: nil
            ))
            let operation = try await manager.createBuildOperation(request: request)
            var errors: [String] = []
            for await event in try await operation.start() {
                if case .diagnostic(let diagnostic) = event, diagnostic.kind == .error { errors.append(diagnostic.message) }
            }
            await operation.waitForCompletion()
            #expect(operation.state == .succeeded, "Build errors: \(errors)")
            #expect(FileManager.default.fileExists(atPath: output.appending(path: "App.app/App").path))
            let resource = output.appending(path: "App.app/LocalPackage_Library.bundle/Message.txt")
            expectNoDifference(try String(contentsOf: resource, encoding: .utf8), "Package fixture\n")
            await coordinator.close()
        } catch {
            await coordinator.close()
            throw error
        }
    }

    @Test(.requiresXcode, .dependencies { $0.out.write = { _, _, _ in } })
    func resolvesGitPackageAtRequestedVersion() async throws {
        let temporary = try TemporaryDirectory(name: "GitPackage")
        let fixtures = fixtureURL("Projects")
        let repository = temporary.url.appending(path: "RemoteLibrary")
        try FileManager.default.copyItem(at: fixtures.appending(path: "LocalPackage"), to: repository)
        for arguments in [
            ["init", "--initial-branch=main"], ["add", "."],
            ["-c", "user.name=Package Test", "-c", "user.email=package@example.com", "commit", "-m", "Fixture"],
            ["tag", "1.2.3"],
        ] {
            _ = try await Subprocess.run(
                .name("git"), arguments: .init(["-C", repository.path] + arguments),
                output: .discarded, error: .discarded
            ).checkSuccess()
        }
        var project = try XcodeProject(url: fixtures.appending(path: "Packages.xcodeproj"))
            .withURL(temporary.url.appending(path: "App.xcodeproj"))
        project.project.packages = [.init(location: .remote(.init(
            repositoryURL: repository.absoluteString, versionConstraint: .version("1.2.3")
        )), traits: [])]
        let builder = try XcodePIFBuilder(project: project)
        let packages = try await XcodePackagePIFBuilder(builder: builder, rootDirectory: temporary.url).build()
        let package = try #require(packages.first { $0.id == "PACKAGE:remotelibrary" })
        #expect(package.projectDir.contains("/checkouts/RemoteLibrary"))
        let product = try #require(package.targets.first { $0.common.name == "Library-product" })
        let workspace = try builder.build(packageProjects: packages)
        #expect(workspace.projects[0].targets[0].common.dependencies.contains { $0.targetId == product.id })
        #expect(FileManager.default.fileExists(atPath: URL(filePath: package.projectDir).appending(path: "Package.swift").path))
        // Like Xcode, the pin is recorded in the project itself.
        let resolved = try String(contentsOf: builder.packageWorkspaceURL.appending(
            path: "xcshareddata/swiftpm/Package.resolved"
        ), encoding: .utf8)
        #expect(resolved.contains("\"version\" : \"1.2.3\""))
    }
    #endif

    private func remote(_ constraint: XCSchema.SwiftPackageVersionConstraint?) -> XcodePIFBuilder.PackageReference {
        .init(sourceRoot: URL(filePath: "/tmp"), package: .init(location: .remote(.init(
            repositoryURL: "https://example.com/Library.git", versionConstraint: constraint
        )), traits: []))
    }
}
