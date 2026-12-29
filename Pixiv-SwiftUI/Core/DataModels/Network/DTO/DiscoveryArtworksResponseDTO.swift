import Foundation

/// `GET /ajax/discovery/artworks` 的响应外层
struct DiscoveryArtworksResponseDTO: Decodable {
    let error: Bool
    let message: String?
    let body: DiscoveryArtworksBodyDTO?

    private enum CodingKeys: String, CodingKey {
        case error, message, body
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        error = try values.decode(Bool.self, forKey: .error)
        message = try values.decodeIfPresent(String.self, forKey: .message)
        body = error ? nil : try values.decodeIfPresent(DiscoveryArtworksBodyDTO.self, forKey: .body)
    }
}

/// 响应 body：只解码发现页需要的两个分组
struct DiscoveryArtworksBodyDTO: Decodable {
    /// 推荐顺序列表（illustId 可能为字符串或数字，广告位可能缺失）
    let recommendedIllusts: [DiscoveryRecommendedIllustDTO]?
    let thumbnails: DiscoveryThumbnailsDTO?
}

struct DiscoveryRecommendedIllustDTO: Decodable {
    let illustId: StringIntValue?
}

/// 缩略图分组：发现页仅消费 illust（novel / novelDraft / novelSeries 等分组忽略）
struct DiscoveryThumbnailsDTO: Decodable {
    let illust: [DiscoveryIllustThumbnailDTO]?
}

/// `thumbnails.illust` 单条目，仅解码发现页需要的字段
struct DiscoveryIllustThumbnailDTO: Decodable {
    let id: StringIntValue?
    let title: String?
    let userId: StringIntValue?
    let userName: String?
    let width: Int?
    let height: Int?
    let tags: [String]?
    let xRestrict: Int?
    /// 部分响应中为 null
    let aiType: Int?
    let isMasked: Bool?
    let illustType: Int?
    let pageCount: Int?
    let bookmarkData: DiscoveryBookmarkDataDTO?
    let url: String?
    let urls: [String: String]?
}

struct DiscoveryBookmarkDataDTO: Decodable {
    let isPrivate: Bool?

    private enum CodingKeys: String, CodingKey {
        case isPrivate = "private"
    }
}

// MARK: - 映射

extension DiscoveryArtworksResponseDTO {

    func makeArtworks() throws -> [DiscoveryArtwork] {
        if error, let message, !message.isEmpty { throw DiscoveryAPIError.rejected(message) }
        guard let body else { throw NetworkError.invalidResponse }

        let illusts = body.thumbnails?.illust ?? []
        var thumbnailsByID = [Int: DiscoveryIllustThumbnailDTO](minimumCapacity: illusts.count)
        for item in illusts {
            guard let value = item.id, let id = Int(value.stringValue) else { continue }
            if thumbnailsByID[id] == nil { thumbnailsByID[id] = item }
        }

        return (body.recommendedIllusts ?? []).compactMap { recommendation in
            guard let value = recommendation.illustId, let id = Int(value.stringValue) else { return nil }
            return thumbnailsByID[id]?.makeArtwork(id: id)
        }
    }
}

extension DiscoveryIllustThumbnailDTO {

    fileprivate func makeArtwork(id: Int) -> DiscoveryArtwork? {
        guard
            let title,
            let userID = userId?.stringValue, !userID.isEmpty,
            let userName, let xRestrict, let illustType,
            let imageURL, !imageURL.isEmpty
        else { return nil }

        return DiscoveryArtwork(
            id: id,
            title: title,
            userID: userID,
            userName: userName,
            imageURL: imageURL,
            width: width ?? 0,
            height: height ?? 0,
            tags: tags ?? [],
            xRestrict: xRestrict,
            aiType: aiType ?? 0,
            isMasked: isMasked ?? false,
            illustType: illustType,
            pageCount: pageCount ?? 1,
            bookmarkIsPrivate: bookmarkData?.isPrivate
        )
    }

    private var imageURL: String? {
        if let large = urls?["1200x1200"], !large.isEmpty, !large.contains("_square") { return large }
        if let url, !url.isEmpty, !url.contains("_square") { return url }
        for size in ["1200x1200", "540x540", "360x360", "250x250"] {
            if let candidate = urls?[size], !candidate.isEmpty { return candidate }
        }
        return url
    }
}
