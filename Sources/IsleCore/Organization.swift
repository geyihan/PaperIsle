import Foundation

/// IDs and tags remain metadata. WikiLayout validates folder names separately before materializing them.
package enum Organization {
    private static let reserved: Set<String> = [".", ".."]
    private static let folderSeparators = CharacterSet(charactersIn: "/\\:")
    private static let tagSeparators = CharacterSet(charactersIn: "#,，")
    private static let locale = Locale(identifier: "en_US_POSIX")
    private static let maxBytesPerCharacter = MemoryLayout<Unicode.Scalar>.size

    package static func key(_ name: String) -> String {
        name.clean.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: locale)
    }

    package static func folderName(_ input: String) throws -> String {
        guard input.utf8.count <= Policy.maxRecord else { throw manifestTooLarge }
        let value = try input.checked("文件夹名称", limit: Policy.maxFolderName)
        guard value.utf8.count <= Policy.maxFolderName * maxBytesPerCharacter,
              !reserved.contains(value), value.rangeOfCharacter(from: folderSeparators) == nil else {
            throw Problem("文件夹名称过长或含有路径分隔符、冒号、单点或双点。")
        }
        return value
    }

    package static func tags(_ input: [String]) throws -> [String] {
        guard input.count <= Policy.maxTags else { throw tagLimit }
        var result: [String] = []
        var seen = Set<String>()
        for tag in input {
            let value = try tag.checked("标签", limit: Policy.maxTagName)
            guard value.utf8.count <= Policy.maxTagName * maxBytesPerCharacter,
                  value.rangeOfCharacter(from: tagSeparators) == nil else {
                throw Problem("单个标签过长或含有井号、逗号。")
            }
            if seen.insert(key(value)).inserted { result.append(value) }
        }
        return result
    }

    package static let tagLimit = Problem("每篇文档最多设置 \(Policy.maxTags) 个标签。")
    package static let manifestTooLarge = Problem("知识库清单超过 \(Policy.maxManifest / Policy.mebibyte) MiB，无法保存更多目录或文档。")
}
