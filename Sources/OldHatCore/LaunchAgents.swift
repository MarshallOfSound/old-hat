import Foundation

/// Finds apps that macOS starts by itself, through a launch agent that runs the app's main executable.
public enum LaunchAgents {
    public static func starts(executable: URL, bundle: URL, in folders: [URL]) -> Bool {
        let target = executable.standardizedFileURL.path
        return folders.contains { folder in
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            return files.contains { file in
                guard file.pathExtension == "plist", let data = try? Data(contentsOf: file),
                      let job = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
                if let inside = job["BundleProgram"] as? String { return bundle.appending(path: inside).standardizedFileURL.path == target }
                guard let program = job["Program"] as? String ?? (job["ProgramArguments"] as? [String])?.first else { return false }
                return URL(filePath: program).standardizedFileURL.path == target
            }
        }
    }
}
