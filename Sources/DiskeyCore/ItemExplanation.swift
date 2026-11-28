import Foundation

public struct ItemExplanation {
    public let description: String
    public let removal: String
    public let match: String?

    public init(item: ScanItem) {
        let pathExtension = item.url.pathExtension.lowercased()
        let parent = item.url.deletingLastPathComponent()
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        let xcode = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/Xcode", isDirectory: true)

        if item.kind == .folder && pathExtension == "utm" {
            description = "This looks like a UTM virtual machine. It may contain an entire Windows installation and the files saved inside it."
            removal = "Removing it could delete the virtual machine, its apps, and its saved files. You may need a backup to get them back."
            match = "The folder ends in .utm, the extension UTM uses for virtual machines."
        } else if item.kind == .folder && item.name == "DerivedData" && parent.path == xcode.path {
            description = "Xcode uses this folder for temporary build files and indexes that help it work with your projects."
            removal = "Xcode can rebuild this data. Your next build or search may take longer while it does."
            match = "The folder is named DerivedData and is in your Library/Developer/Xcode folder."
        } else if item.kind == .file && pathExtension == "dmg",
                  let downloads, item.url.path.hasPrefix(downloads.path + "/") {
            description = "This looks like a downloaded Mac disk image, often used to install an app."
            removal = "An app you already copied to Applications will still be there. To use this disk image again, you would need another copy."
            match = "The file ends in .dmg and is inside your Downloads folder."
        } else {
            description = "Diskey doesn’t recognize this item."
            if item.kind == .symbolicLink {
                removal = "This is a symbolic link. Removing the link itself would remove a shortcut and leave the linked item in place."
            } else {
                removal = "Diskey can’t tell which apps or files may depend on this item."
            }
            match = nil
        }
    }
}
