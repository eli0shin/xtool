import Foundation
private import XcodeProj

extension XCSchema.Project {
    public func pbxprojRepresentation(
        name: String,
        projectDirPath: String = "",
        packagesWithoutTraits: Set<String> = [],
    ) throws -> Data {
        let xcprojData = try self.jsonRepresentation()
        let pbxproj = try PBXProj(xcprojData: xcprojData, projectName: name)
        let rootProject = try pbxproj.rootProject()
        rootProject?.projectDirPath = projectDirPath
        for package in rootProject?.remotePackages ?? [] where package.traits == nil {
            if let url = package.repositoryURL, packagesWithoutTraits.contains(url) { package.traits = [] }
        }
        for package in rootProject?.localPackages ?? [] where package.traits == nil {
            if packagesWithoutTraits.contains(package.relativePath) { package.traits = [] }
        }
        // dataRepresentation should never return nil
        return try pbxproj.dataRepresentation() ?? Data()
    }

    public init(pbxprojRepresentation data: Data) throws {
        let pbxproj = try PBXProj(data: data)
        let xcprojData = try pbxproj.xcprojData()
        try self.init(jsonRepresentation: xcprojData)
    }
}

extension XCSchema.SwiftPackageLocation {
    /// The remote package's URL, or the local package's path, as written in the project.
    var reference: String {
        switch self {
        case .local(let package): package.path
        case .remote(let package): package.repositoryURL
        }
    }
}

extension PBXProject {
    /// The URLs and paths of packages whose `traits` are present but empty.
    var packagesWithoutTraits: Set<String> {
        Set(remotePackages.filter { $0.traits?.isEmpty == true }.compactMap(\.repositoryURL)
            + localPackages.filter { $0.traits?.isEmpty == true }.map(\.relativePath))
    }
}
