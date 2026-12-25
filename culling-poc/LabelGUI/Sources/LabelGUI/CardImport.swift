import Foundation
import AppKit
import CryptoKit
import Darwin

// MARK: - 存储卡导入：插卡 → 问一声 → 复制到「图片/yyyyMMdd」→ 打开、开始分析
//
// 数据安全的几条铁律，每条都有代码兜底，不只是注释：
// 1. 存储卡只读。这里对源文件只有「读」；所有写 / 改名 / 删除先过 `requireInside(_:_:)`，
//    路径不在目标文件夹里直接抛错 —— 存储卡上的文件一个字节都不会动，导完也不删卡。
// 2. 目标里绝不覆盖。目标文件夹里同名（不分大小写）已经是别的照片 → 整组（同一文件夹里同名的
//    RAW+JPG）一起换名（_2、_3…），RAW+JPG 还配得上；复制时也按整张看：计划之后目标里冒出同名文件，
//    整张跳过（不拆开）；最后一步用 renamex_np(RENAME_EXCL)，目标已存在就失败，算第二道闸。
// 3. 先写隐藏的 `.名字.part`，大小对上、**从盘上**重新读一遍的 SHA-256 和读卡时算的对上，再改成正式名字；
//    取消 / 出错删掉 .part（前面带点，分析扫描也看不到它）。读写都绕过系统缓存，两步怎么交叠见 CardCopyPipeline.swift。
// 4. 开始前查空间，不够就不开始，不会导一半把盘写满。
// 5. 「目标里已经有了」要整份逐字节一样才算（大小、头尾指纹只是先筛）—— 中间坏了一块的旧副本
//    不能顶替卡上的原片。
// 6. 卡上有读不出来的地方、有没导的文件，都要说出来，不能装作卡上就这么多。
//
// 视频（2026-12-01）：卡上的视频都放进目标里的「视频」子文件夹（第二份备份里也是），走同一个 copyOne、同一本账本。
// 和照片分开算：照片先导完再导视频；每个视频自己一条，不和同名的照片配对。
// 视频在卡上的位置各家不一样（2026-12-23）：DCIM 里的，和 DCIM 以外 cameraVideoPaths 那张表里的（索尼、佳能新机、AVCHD……）
// 都导，不带卡上的目录。拆开就没法用的（P2 画面和声音分开存、CinemaDNG 一帧一个文件）和不认识的位置上的视频不导，
// 但要数出来、提醒先别格式化。
//
// 「以前导入过」记在 appDataDir/import_ledger.json：原文件名|大小|指纹（头尾各 64KB 的 SHA-256）。
// 只有复制并校验通过、或整份比对一致的才记。不用修改时间 —— FAT 卡的时间只精确到 2 秒，
// 有的读卡器 / 系统组合还会改写它。
enum CardImporter {
    /// 导入哪些：分析认的全部（ImageLoader，都是本机 ImageIO 解得开的），再加解不开、但确实是相机
    /// 照片的格式（GoPro GPR、Mamiya MEF、柯达 KDC、适马 X3F、Insta360 INSP）—— 导进来不丢，只是分析看不到。
    static let photoExtensions: Set<String> = ImageLoader.imageExtensions.union(["gpr", "mef", "kdc", "x3f", "insp"])
    /// 确认框里数 RAW 用。
    static let rawLikeExtensions: Set<String> = ImageLoader.rawExtensions.union(["gpr", "mef", "kdc", "x3f"])
    static let videoExtensions: Set<String> = [
        "mp4", "mov", "mts", "m2ts", "avi", "mxf", "crm", "braw", "insv", "r3d", "mpg", "mpeg", "m4v", "3gp",
        // 尼康 N-RAW（旁边同名的 MP4 只是低码率代理）、GoPro MAX、大疆 Osmo 360、老式标清摄像机（JVC / 松下 / 佳能 FS）。
        "nev", "360", "osv", "mod", "tod",
    ]
    /// 相机自己写在 DCIM 里的配套小文件（视频缩略图、低码率代理、目录、元数据）：不导，也不当成
    /// 「没导的其他文件」去提醒。录音备注（WAV）不在这里 —— 那是拍摄者录的，要提一句。
    static let sidecarExtensions: Set<String> = [
        "thm", "lrv", "lrf", "ctg", "xml", "xmp", "dat", "ind", "bdm", "cpi", "mpl", "bin", "ini", "db", "tmp", "lst",
    ]
    /// 视频放进目标里的这个子文件夹。不加进 ImageLoader.excludedSubfolders：分析本来就不认视频，加了反而会把用户自己
    /// 叫「视频」的文件夹里的照片漏掉。
    static let videoSubfolder = "视频"
    /// DCIM 以外，各家相机放视频的位置（相对卡根目录的路径，不分大小写）：这里的视频照导。写得窄是故意的 ——
    /// 根目录有 DCIM 的外置硬盘也算卡，用户自己叫 Private、Cinema 的文件夹里的片子不能一起搬过来。
    static let cameraVideoPaths = [
        // 索尼 XAVC S / HS（SD 卡在 PRIVATE 里，CFexpress A 卡直接在根目录）、FX6 这类的 MXF、AVCHD（索尼 / 松下 / 佳能）。
        #"^(PRIVATE/)?(M4ROOT|XDROOT|AVCHD)/"#,
        // 索尼早几年的 MP4、XDCAM EX；老式标清摄像机的 .MOD。
        #"^(MP_ROOT|BPAV|SD_VIDEO)/"#,
        // 佳能 R5 Mark II / R6 Mark III 起：MP4 在 XFVC、RAW 在 CRM，DCIM 里只有照片。
        #"^(XFVC|CRM)/REEL_"#,
        // 佳能 XF-AVC 摄像机。
        #"^CONTENTS/CLIPS"#,
        // 适马 fp 的 MOV（A001_001_20220725.MOV）；CinemaDNG 在它下面的子文件夹里，见 plan。
        #"^CINEMA/[A-Z]\d{3}_\d{3}[^/]*\.MOV$"#,
    ].joined(separator: "|")
    /// DCIM 以外这些位置上的图是视频缩略图，不是照片：缩略图文件夹，和相机自己的视频文件夹里面。
    static let thumbnailPaths = [
        #"(^|/)(THMBNL|THM|THUMB|THUMBNAIL|THUMBNAILS|ICON)/"#, #"^CONTENTS/"#, cameraVideoPaths,
    ].joined(separator: "|")
    /// 上面那些位置（和 P2）在卡根目录下的头一级：整个看完。其余文件夹只看个大概（elsewhereBudget）。
    static let cameraTopFolders: Set<String> = [
        "PRIVATE", "M4ROOT", "XDROOT", "AVCHD", "MP_ROOT", "BPAV", "SD_VIDEO", "XFVC", "CRM", "CONTENTS", "CINEMA",
    ]
    /// 没有 DCIM、只录视频的卡靠这些认（相对卡根目录）。只收一看就是相机建的：CRM、CINEMA 这种名字普通硬盘上也会有。
    static let videoCardMarkers = [
        "PRIVATE/M4ROOT", "PRIVATE/XDROOT", "PRIVATE/AVCHD", "M4ROOT/CLIP", "XDROOT/Clip", "AVCHD/BDMV", "MP_ROOT",
        "SD_VIDEO", "BPAV/CLPR", "XFVC", "CONTENTS/CLIPS001", "CONTENTS/VIDEO",
    ]
    /// 不认识的文件夹一共最多看这么多项、往下 4 层：够在相机卡上发现「别处还有视频」，又不会把当成卡的 4TB 外置硬盘翻一遍。
    static let elsewhereBudget = 5_000
    static let ledgerFileName = "import_ledger.json"
    /// 空间余量：导完系统盘至少还剩 1 GB。
    static let spaceMargin: Int64 = 1 << 30

    // MARK: 类型

    struct Volume: Identifiable, Hashable {
        let root: URL
        let name: String
        /// 卷的 UUID（FAT / exFAT 卡由卷序列号来）：记「不导入」用，卷名大家都叫 EOS_DIGITAL / Untitled。
        let uuid: String?
        var id: String { root.path }
    }

    struct Copy: Hashable {
        let source: URL
        let target: URL
        let size: Int64
        let modified: Date?
        let created: Date?
        /// 卡上的原文件名 —— 账本按它记（换了名的也认得出是同一张）。
        let originalName: String
        /// 同一张照片（RAW+JPG）的几个文件共用一个：数「张」、复制时整张一起看。
        let shot: String
        /// 视频：写进「视频」子文件夹（folder(in:)），不算「张」。
        var isVideo = false

        /// 这个文件该写进哪个文件夹（root = 导入位置或备份位置）。requireInside 拿它比，不拿 target 自己的上一级比。
        func folder(in root: URL) -> URL {
            isVideo ? root.appendingPathComponent(CardImporter.videoSubfolder, isDirectory: true) : root
        }
    }

    /// 视频那一半的计划（照片那一半是 Plan.copies 那些）。
    struct VideoPlan {
        /// 这次导不导视频（确认框「视频也导入」）。不导也照样数：要说清楚有几个没导。
        var included = true
        var copies: [Copy] = []
        /// 「视频」里已经有、整份逐字节一样的。
        var alreadyThere: [(key: String, path: String)] = []
        /// 没导过的（勾了重导就是全部）：个数、字节 —— 「视频也导入」关着时也照样算。
        var newCount = 0
        var newBytes: Int64 = 0
        var skippedImported = 0
        /// 以前导过、这次跳过的里面，已经不在原来位置的（个）。同 Plan.importedGone。
        var importedGone = 0
        /// 上次备份没写成、备份里到现在还没有、这次也不会补的（个）。同 Plan.backupOwed。
        var backupOwed = 0
        var skippedInDest = 0
        var renamed = 0
        var renamedExample: String?
        /// 目标里的「视频」不是文件夹（是个文件 / 替身）：视频放不进去，照片照常导。
        var folderIssue: String?
        /// 卡上不导的视频（P2、CinemaDNG 要整个文件夹一起拷；不认识的位置上的）：个数和一个例子（相对卡根目录的路径）。
        var outsideCount = 0
        var outsideExample: String?
        /// 它们在卡根目录下的哪几个文件夹里：提醒要点名整个拷（P2 只拷 VIDEO 就没声音了）。
        var outsideTops: [String] = []

        var bytes: Int64 { copies.reduce(0) { $0 + $1.size } }
        /// 关着「视频也导入」、没导的视频（个）。
        var leftOut: Int { included ? 0 : newCount }
    }

    struct Plan: Identifiable {
        let id = UUID()
        let source: URL
        let sourceName: String
        let destination: URL
        /// 必须已经在的那一级（外接盘上的导入根目录 / 「导进已有的文件夹」）：导的时候不在了就停，
        /// 不顺着建一串目录（盘没挂上时会建到系统盘上去）。nil = 「图片」那条老路。
        let mustExist: URL?
        let copies: [Copy]
        /// 目标里已经有、整份逐字节一样的 —— 记进账本，不再复制。
        let alreadyThere: [(key: String, path: String)]
        /// 卡上的照片：张数（RAW+JPG 算一张）、文件数。
        let cardShots: Int
        let cardFiles: Int
        /// 以前导入过、这次不导的（张）。
        let skippedImported: Int
        /// 以前导过、这次跳过的照片里，已经不在原来位置的（挪走、改名、删了，那块盘没插上；张。视频的在 videos 里）：
        /// 卡上这一份可能是唯一一份，不能说「可以格式化了」。
        let importedGone: Int
        /// 以前导入到了哪些文件夹（给提示用），和最常见的那个还在不在。
        let previousFolders: [String]
        let previousFolderGone: Bool
        /// 以前导到的文件夹在一块现在没插上的盘上（/Volumes/<名字>）：那不是「文件夹没了」，是盘没插。
        let previousVolumeOffline: String?
        /// 目标里已经有、内容一模一样的（张）。
        let skippedInDest: Int
        /// 和目标里别的照片重名、整组改了名的（张）。
        let renamedShots: Int
        /// 改了名的里面，RAW+JPG 一起改的（张）—— 只有这些才是「改了名还是一对」。
        let renamedWithPair: Int
        /// 改了名的头一个新主名（确认框举例：IMG_0001_2）。
        let renamedExample: String?
        /// 改了名的里面，目标里同主名的是另一类（RAW↔JPG）、但文件头读不全（拍摄时间 / SubSec / 型号 /
        /// 机身序列号）、认不准是不是同一帧的（张）—— 这些没配成一对，会多出一张。
        let unconfirmedHalves: Int
        /// 目标里同主名只有另一类、文件头确认是同一帧（RAW、JPG 分卡存的另一张卡）：补在旁边、不改名（张）。
        let pairedShots: Int
        /// 卡上能导的视频（个，导过的也算）。
        let videoCount: Int
        let videos: VideoPlan
        /// 上次备份没写成、备份里到现在还没有、这次也不会补的照片（张）：不能说「可以格式化了」。
        var backupOwed = 0
        /// 卡上 0 字节的照片、视频（相对卡根目录的路径）：多半是没写完的，卡上也许还能用恢复软件找回来。
        var emptyFiles: [String] = []
        /// DCIM 和相机视频文件夹以外的照片：不导，只数出来提醒（个数、几个例子）。
        var strayPhotoCount = 0
        var strayPhotoExamples: [String] = []
        /// 不是照片、不是视频、也不是相机配套小文件的（录音备注、不认识的格式）：个数和几个例子。
        let otherCount: Int
        let otherExamples: [String]
        /// 卡上读不出来的地方（相对卡根目录的路径）。非空 = 卡上的照片可能比这里数的多。
        let scanProblems: [String]
        let includeImported: Bool
        /// 目标文件夹里原来就有的文件数（同一天导第二张卡时提示「会放在一起」）。
        let existingInDest: Int
        var freeBytes: Int64?
        /// 第二份备份（没开 = nil）。
        var backup: Backup?
        /// mustExist 在哪块盘上（CardImporter.volumeIdentity）：确认那一刻的，开始导之前再比一次。importFromCard 重做计划时
        /// 带着确认时的这一个（重做的计划是现在的样子：排队时盘被拔、原路径留下空文件夹的话，现在算出来的就是系统盘）。
        var mustExistVolume: String?

        /// 照片 + 视频：空间、进度条都按它算。
        var totalBytes: Int64 { photoBytes + videos.bytes }
        var photoBytes: Int64 { copies.reduce(0) { $0 + $1.size } }
        var fileCount: Int { copies.count + videos.copies.count }
        /// 有新的照片或视频要导（只有视频的卡也要问）。
        var hasNew: Bool { fileCount > 0 }
        var shotCount: Int { Set(copies.map(\.shot)).count }
        var rawCount: Int { copies.filter { CardImporter.rawLikeExtensions.contains($0.target.pathExtension.lowercased()) }.count }
        var enoughSpace: Bool { primaryEnoughSpace && backupEnoughSpace }
        /// 有照片这一半的事（导、记进账本、补备份）。没有的话直接在后台导视频，不用停下分析。
        var hasPhotoWork: Bool {
            !copies.isEmpty || !alreadyThere.isEmpty || backup?.fromPrimary.contains { !$0.isVideo } == true
        }
        /// 有视频要导，或者（勾了重导）视频要补备份。
        var hasVideoWork: Bool { videos.included && videos.newCount > 0 }
        /// 有事可做：有新照片、新视频要导，或者（勾了重导时）只是要补备份。
        var hasWork: Bool { hasNew || (backup?.fileCount ?? 0) > 0 }
        /// 勾了「以前导入过的也再导一遍」、开着备份，以前导到的那个文件夹还在、却不是这次的目标（换了一天，或者上次是
        /// 「这次导进一个已有的文件夹」）：多半是照提醒来补备份的，可这样会整张再复制一份到新文件夹（备份也写进新的同名
        /// 文件夹），原来那份备份照样缺着。确认框提醒一句、给「改成导进那个文件夹」（审查发现）。
        var reimportElsewhere: URL? {
            guard includeImported, backup != nil, hasNew, let first = previousFolders.first else { return nil }
            let folder = URL(fileURLWithPath: first).standardizedFileURL
            let here = destination.standardizedFileURL
            guard folder.path != here.path, folder.resolvingSymlinksInPath().path != here.resolvingSymlinksInPath().path,
                  CardImporter.directoryExists(folder) else { return nil }
            return folder
        }
        /// 导入位置那块盘够不够（备份在同一块盘上就连备份一起算）。
        var primaryEnoughSpace: Bool {
            guard let free = freeBytes else { return true }
            var alsoBackup: Int64 = 0
            if let backup, backup.sameVolume { alsoBackup = backup.totalBytes }
            let need = totalBytes + alsoBackup
            return free >= need + CardImporter.spaceMargin
        }
        var backupEnoughSpace: Bool {
            guard let backup, !backup.sameVolume, let free = backup.freeBytes else { return true }
            return free >= backup.totalBytes + CardImporter.spaceMargin
        }

        /// 第二份备份（Photo Mechanic 的 Secondary、Lightroom 的「Make a Second Copy To」）：主目标那份校验过
        /// 以后，从主目标那份再走一遍 copyOne 写到备份盘 —— 同样 .part + SHA-256 校验、绝不覆盖。两边用同一个
        /// 名字（选名字时两边都得空着）。账本照旧只记主目标。
        struct Backup {
            let destination: URL
            /// 备份根目录（必须已经在：盘拔了就停备份，不顺着建目录）。
            let mustExist: URL?
            /// 主目标复制完、要再备份一份的文件（按主目标里的路径）。
            let afterPrimary: Set<String>
            /// 主目标里已经有、备份里还没有的：从主目标那份补过去（「补备份」：勾「以前导入过的也再导一遍」再插卡）。
            let fromPrimary: [Copy]
            /// 备份里已经有、内容一样的文件数。
            let alreadyBackedUp: Int
            /// 主目标里已经有、备份里同名的却是别的文件：名字改不了，这几张没法备份（张）。
            let conflicts: Int
            let existingInBackup: Int
            /// 要往备份写的字节、文件数。
            let totalBytes: Int64
            let fileCount: Int
            var freeBytes: Int64?
            /// 和导入位置在同一块盘上（空间一起算；盘坏了两份一起没 —— 确认框提醒一句）。var：离屏快照假装两块盘。
            var sameVolume: Bool
            /// 备份根目录在哪块盘上（同 Plan.mustExistVolume）：开始备份之前再比一次。
            var mustExistVolume: String?
            /// 没法备份的那些：主目标里的路径 → 备份里本来该在的路径。账本上记着「备份欠着」。
            var conflictTargets: [String: String] = [:]
        }
    }

    /// 导完、等着打开的那批（BatchStore.finishedImport）。
    struct FinishedImport: Equatable {
        let folder: URL
        let analyze: Bool
        let shots: Int
    }

    /// 导进来的一个文件：从哪来、到哪去、整份的 SHA-256。
    struct Record {
        let source: String
        let target: String
        let size: Int64
        let sha256: String
        let at: Date
        /// 第二份备份也写成了。
        var backedUp = false
    }

    struct Failure {
        let name: String
        let reason: String
    }

    struct Outcome {
        /// 计划要复制的文件数：中途停下时「没导进来」按它算（failed 只数试过的）。
        var plannedFiles = 0
        var copiedFiles = 0
        var copiedShots = 0
        var copiedVideos = 0
        var copiedBytes: Int64 = 0
        /// 照片那一半都走完了（后面只剩视频）：视频导到一半停了，照片照样能打开、分析。
        var photosDone = false
        /// 关着「视频也导入」、没导的视频；导不了的视频和一个例子（都照搬计划）。
        var videosLeftOut = 0
        var videosOutside = 0
        var videosOutsideExample: String?
        var videosOutsideTops: [String] = []
        /// 和「视频」里别的文件重名、改了名的视频（个）和一个例子。
        var renamedVideos = 0
        var renamedVideoExample: String?
        var failed: [Failure] = []
        var cancelled = false
        /// 整个停下来的原因（卡拔了、盘满了、空间不够、目标建不出来）。
        var aborted: String?
        /// 计划时卡上读不出来的地方（照搬 Plan.scanProblems，导完一起提醒）。
        var scanProblems: [String] = []
        /// 导进来的里面和目标里别的照片重名、改了名的（张）和一个例子（新主名）—— 导完照实说一句：
        /// 双读卡器同时插两张卡时，确认框里的改名数是前一张卡导到一半时算的，不准。
        var renamedShots = 0
        var renamedExample: String?
        /// 第二份备份（没开 = nil）：写到哪、该写几个、写成了几个、哪些没写成。
        var backupDestination: URL?
        var backupPlannedFiles = 0
        var backupCopiedFiles = 0
        var backupFailed: [Failure] = []
        /// 备份整个停了的原因（备份盘拔了、满了、空间不够、和导入位置重叠）—— 主目标照常导完。
        var backupAborted: String?
        /// 主目标里已经有、备份里同名的却是别的文件，没法备份（张）。
        var backupConflicts = 0
        /// 这次导到的文件夹（补备份要导回这里 —— 提醒里写出来）。
        var destination: URL?
        /// 导进来的每一个文件（导入清单，ImportManifest）。
        var records: [Record] = []
        /// 导入清单写到了哪（一个都没导进来、写不了 = nil）。
        var manifest: URL?
        var elapsed: TimeInterval = 0
    }

    enum ImportError: LocalizedError {
        case unsafePath(String)
        case targetExists(String)
        case sizeMismatch(String)
        case verifyFailed(String)
        case cancelled
        /// 计划阶段：卡（或目标文件夹）整个读不了。
        case unreadable(String)
        /// 读卡出错（文件名, 原因）—— 只有这类、校验 / 大小不对的才算「存储卡可能坏了」。
        case readFailed(String, String)
        /// 写目标出错（文件名, 原因）。
        case writeFailed(String, String)
        case diskFull(String)

        var errorDescription: String? {
            switch self {
            case .unsafePath(let p): return "拒绝写到目标文件夹以外：\(p)"
            case .targetExists(let n): return "目标里已经有 \(n)（计划之后才出现的），没覆盖它"
            case .sizeMismatch(let n): return "\(n) 复制后大小不对（读卡不稳？）"
            case .verifyFailed(let n): return "\(n) 复制后校验对不上（读卡不稳？）"
            case .cancelled: return "已取消"
            case .unreadable(let p): return "读不了 \(p)"
            case .readFailed(let n, let why): return "\(n) 读不出来（\(why)）"
            case .writeFailed(let n, let why): return "\(n) 写不进目标文件夹（\(why)）"
            case .diskFull(let n): return "目标盘满了，\(n) 没写完"
            }
        }

        /// 不带文件名的短原因（失败列表、导入提醒里文件名已经写在前面了）。
        var shortReason: String {
            switch self {
            case .unsafePath: return "拒绝写到目标文件夹以外"
            case .targetExists(let n): return "目标里已经有 \(n)，没覆盖"
            case .sizeMismatch: return "复制后大小对不上，读卡不稳？"
            case .verifyFailed: return "复制后校验对不上，读卡不稳？"
            case .cancelled: return "已取消"
            case .unreadable: return "读不了"
            case .readFailed(_, let why): return "读不出来：\(why)"
            case .writeFailed(_, let why): return "写不进目标文件夹：\(why)"
            case .diskFull: return "目标盘满了"
            }
        }
    }

    // MARK: 账本

    struct Ledger {
        struct Entry: Codable {
            var dest: String
            var at: Date
            /// 导的时候开着备份、这份没备份成：备份里本来该在的路径。那里有了同样大小的文件就算补上了。
            var owes: String?
        }
        /// 记账时顺带说备份怎样了。keep：这次没管备份（没开、这次不备份），以前欠的照旧欠着。
        enum BackupNote {
            case keep, done
            case owed(String)
        }
        private(set) var entries: [String: Entry] = [:]
        /// 这一份里新记的（还没并进盘上那份的）。
        private var fresh: [String: (entry: Entry, backup: BackupNote)] = [:]
        private static let fileLock = NSLock()
        /// 「原文件名|大小」索引：新卡（一张都没导过）不用读卡算指纹。
        private var prefixes: Set<String> = []
        /// 最多记这么多（约 15 张满卡），超了一次扔掉最早的到 90%（不是每记一条就排一次序 ——
        /// 到上限以后一次导入 4000 个文件会排 4000 次 6 万条）。var：无头测试 `--ledger-cap` 调小。
        static var cap = 60_000

        static func key(name: String, size: Int64, fingerprint: String) -> String {
            "\(name)|\(size)|\(fingerprint)"
        }

        /// 读账本。`backupCorrupt`：文件在、但解不开（被别的程序改坏了）→ 先改名另存一份再从空账本开始，
        /// 别让接下来的保存把全部导入记录盖掉。只有要写账本的（execute）才传 true，计划是只读的。
        static func load(from url: URL, backupCorrupt: Bool = false) -> Ledger {
            var ledger = Ledger()
            guard let data = try? Data(contentsOf: url) else { return ledger }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let file = try? decoder.decode(File.self, from: data) {
                ledger.entries = file.entries
                ledger.prefixes = Set(file.entries.keys.map(Self.prefix(of:)))
            } else if backupCorrupt {
                let stamp = Int(Date().timeIntervalSince1970)
                let aside = url.deletingLastPathComponent().appendingPathComponent("import_ledger.corrupt-\(stamp).json")
                try? FileManager.default.moveItem(at: url, to: aside)
            }
            return ledger
        }

        /// 存盘：和盘上现在那份合起来再写 —— 后台导视频的时候可能又在导另一张卡的照片，各写各的整份会把对方刚记的盖掉。
        mutating func merge(into url: URL) throws {
            Self.fileLock.lock()
            defer { Self.fileLock.unlock() }
            var onDisk = Ledger.load(from: url)
            if onDisk.entries.isEmpty { onDisk = self }
            for (key, new) in fresh { onDisk.record(key, dest: new.entry.dest, at: new.entry.at, backup: new.backup) }
            try onDisk.save(to: url)
            onDisk.fresh = [:]
            self = onDisk
        }

        private func save(to url: URL) throws {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(File(version: 1, entries: entries)).write(to: url, options: .atomic)
        }

        func mightContain(name: String, size: Int64) -> Bool { prefixes.contains("\(name)|\(size)") }
        func entry(for key: String) -> Entry? { entries[key] }

        mutating func record(_ key: String, dest: String, at date: Date = Date(), backup: BackupNote = .keep) {
            var note = backup
            if case .keep = note, let earlier = fresh[key]?.backup { note = earlier }
            let owes: String?
            switch note {
            case .keep: owes = entries[key]?.owes
            case .done: owes = nil
            case .owed(let path): owes = path
            }
            let entry = Entry(dest: dest, at: date, owes: owes)
            entries[key] = entry
            fresh[key] = (entry, note)
            prefixes.insert(Self.prefix(of: key))
            if entries.count > Self.cap {
                let keep = max(1, Self.cap * 9 / 10)
                let drop = entries.sorted { $0.value.at < $1.value.at }.prefix(entries.count - keep)
                for (k, _) in drop { entries[k] = nil }
                prefixes = Set(entries.keys.map(Self.prefix(of:)))
            }
        }

        private static func prefix(of key: String) -> String {
            // 文件名里可以有「|」吗？相机不会；就算有，最后一段是指纹，按最后一个「|」切。
            guard let cut = key.range(of: "|", options: .backwards) else { return key }
            return String(key[..<cut.lowerBound])
        }

        private struct File: Codable {
            var version: Int
            var entries: [String: Entry]
        }
    }

    // MARK: 找卡

    /// 这个宗卷是相机存储卡吗：卷像存储卡（CardVolumeFacts.media：可移除 / 可推出，或者外接的固定磁盘 —— CFexpress
    /// 读卡器就这样报）、根目录有 DCIM 文件夹，或者有相机录视频建的文件夹（只录视频的卡可以没有 DCIM）。
    /// 插上任何盘（Time Machine 备份盘、网络共享、DMG）都会收到挂载通知，别去扫 4TB 的备份盘：先看卷属性，像卡才去看这几个文件夹。
    /// 第一次访问可移除宗卷会弹系统授权框 —— 别在主线程上调。
    static func cardVolume(at root: URL) -> Volume? {
        guard let facts = volumeFactsOverride?(root) ?? volumeFacts(of: root), facts.media == .possible else { return nil }
        guard hasCameraFolders(root) else { return nil }
        let uuid = (try? root.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        return Volume(root: root, name: facts.name ?? root.lastPathComponent, uuid: uuid)
    }

    /// 根目录下有相机建的文件夹：DCIM，或者 videoCardMarkers 里的一个。
    static func hasCameraFolders(_ root: URL) -> Bool {
        (["DCIM"] + videoCardMarkers).contains { isDirectory(root.appendingPathComponent($0)) }
    }

    /// 有插着的、像存储卡的盘（和 cardVolume 同一条），但系统不让读（「隐私与安全性 › 文件与文件夹 › 可移除的宗卷」没开）——
    /// 这时 cardVolume 看不到 DCIM，会被当成「没插卡」。手动「从存储卡导入…」找不到卡时用它说清楚。
    /// 会读每个这样的盘的根目录（可能弹系统授权框）：只给界面里手动点的那条路用，无头参数走不到。
    static func removableAccessDenied() -> Bool {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                                         options: [.skipHiddenVolumes]) ?? []
        for root in urls {
            guard volumeFacts(of: root)?.media == .possible else { continue }
            do {
                _ = try FileManager.default.contentsOfDirectory(atPath: root.path)
            } catch {
                if let code = posixCode(error), code == EPERM || code == EACCES { return true }
            }
        }
        return false
    }

    /// 现在插着的相机存储卡。
    static func mountedCards() -> [Volume] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                                         options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap(cardVolume(at:))
    }

    /// 默认目标：「图片」文件夹里以今天日期命名的文件夹（20261014）。
    static func defaultDestination(now: Date = Date()) -> URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures")
        return pictures.appendingPathComponent(dayFormatter.string(from: now), isDirectory: true)
    }

    /// 钉 en_US_POSIX + 公历：系统设成佛历时「yyyy」会变成 2569。
    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = .current
        f.dateFormat = "yyyyMMdd"
        return f
    }()

    /// 界面上怎么称呼目标：「图片 › 20261014」；不在「图片」里就写路径（家目录缩成 ~）。
    static func displayPath(_ url: URL) -> String {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first?.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if let pictures, path.hasPrefix(pictures + "/") {
            return "图片 › " + path.dropFirst(pictures.count + 1).split(separator: "/").joined(separator: " › ")
        }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    // MARK: 计划（只读：读卡、读目标文件夹，什么都不写）

    private struct CardFile {
        let url: URL
        let name: String
        let ext: String
        let size: Int64
        let modified: Date?
        let created: Date?
    }

    /// 出哪一半的计划。界面上照片和视频分两次导（照片导完就能打开、分析，视频在后台接着导），各自开始时重做自己那一半。
    /// videos：照片那一段之后的视频段，照片不再看。videosAlone：这张卡只有视频要导（没有照片段）——
    /// 照片不排计划，可「以前导过的还在不在、备份欠不欠」还得数：说不说「可以格式化了」全看它。
    enum Part { case all, photos, videos, videosAlone }

    /// `progress`：要整份比对目标里的同名文件时说一声（重导进同一个文件夹时可能要读很久）。
    /// `backup`：第二份备份写到哪（Target 的 destination / mustExist；没开备份 = nil）。
    /// `includeVideos`：视频也导（不给默认值：漏传一处，重做的计划就和确认框上看到的不一样）。
    static func plan(source: URL, destination: URL, mustExist: URL? = nil, backup: Target? = nil,
                     ledger: Ledger, includeImported: Bool, includeVideos: Bool, part: Part = .all,
                     cancel: AnalysisEngine.CancelFlag? = nil,
                     progress: ((String) -> Void)? = nil) throws -> Plan {
        let fm = FileManager.default
        let dcim = source.appendingPathComponent("DCIM")
        // 照片只在 DCIM 里找；不是卡（没有相机建的文件夹）就把它当普通文件夹，整个看。
        let isCard = hasCameraFolders(source)
        let scanRoot: URL? = isDirectory(dcim) ? dcim : (isCard ? nil : source)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey,
                                      .contentModificationDateKey, .creationDateKey]
        // 不用 .skipsHiddenFiles：它也会跳过带「隐藏」标记的文件 —— FAT 卡上的隐藏属性（比如尼康的
        // 「隐藏图像」）就是这个标记，那些是真照片（审查发现）。只跳过名字以点开头的（._ 文件、.Trashes）。
        var problems: [String] = []
        var firstError: Error?
        func relative(_ url: URL) -> String {
            let root = source.standardizedFileURL.path
            let path = url.standardizedFileURL.path
            return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : url.lastPathComponent
        }
        func readError(_ url: URL, _ error: Error) -> Bool {
            if firstError == nil { firstError = error }
            let rel = relative(url)
            if !problems.contains(rel) { problems.append(rel) }
            return true
        }
        var files: [CardFile] = []
        var videoFiles: [CardFile] = []
        var others: [String] = []
        var emptyFiles: [String] = []
        var strayPhotoCount = 0
        var strayPhotoExamples: [String] = []
        // 只录视频的卡（没有 DCIM）不扫这一遍：M4ROOT/THMBNL 里的缩略图会被当成照片。
        if let scanRoot {
            // 卡上不跳「包」：装了 RED 的软件以后 .RDC 文件夹可能被系统当成一个包，里面的视频会不声不响地漏掉。
            guard let enumerator = fm.enumerator(at: scanRoot, includingPropertiesForKeys: keys,
                                                 options: isCard ? [] : [.skipsPackageDescendants],
                                                 errorHandler: readError) else {
                throw ImportError.unreadable(scanRoot.path)
            }
            for case let url as URL in enumerator {
                if cancel?.isSet == true { throw ImportError.cancelled }
                let name = url.lastPathComponent
                let v = try? url.resourceValues(forKeys: Set(keys))
                if name.hasPrefix(".") {
                    if v?.isDirectory == true { enumerator.skipDescendants() }
                    continue
                }
                // 读不出属性（卡不稳）：记成读不出来的地方，别不吭声地少一张。
                guard let v else {
                    let rel = relative(url)
                    if !problems.contains(rel) { problems.append(rel) }
                    continue
                }
                guard v.isRegularFile == true else { continue }
                let ext = url.pathExtension.lowercased()
                if v.fileSize == 0, photoExtensions.contains(ext) || videoExtensions.contains(ext) {
                    emptyFiles.append(relative(url))
                }
                if photoExtensions.contains(ext) {
                    files.append(CardFile(url: url, name: name, ext: url.pathExtension, size: Int64(v.fileSize ?? 0),
                                          modified: v.contentModificationDate, created: v.creationDate))
                } else if videoExtensions.contains(ext) {
                    videoFiles.append(CardFile(url: url, name: name, ext: url.pathExtension, size: Int64(v.fileSize ?? 0),
                                               modified: v.contentModificationDate, created: v.creationDate))
                } else if !sidecarExtensions.contains(ext) {
                    others.append(name)
                }
            }
        }

        var videoPlan = VideoPlan()
        videoPlan.included = includeVideos
        func leaveOnCard(_ rel: String) {
            videoPlan.outsideCount += 1
            if videoPlan.outsideExample == nil { videoPlan.outsideExample = rel }
            let top = String(rel.prefix { $0 != "/" })
            if !videoPlan.outsideTops.contains(top) { videoPlan.outsideTops.append(top) }
        }
        // DCIM 以外的视频：相机放视频的位置上的照导，别的只数。照片不在这里找 —— 这些文件夹里的图都是视频缩略图。
        // （不是卡、没有相机文件夹时 scanRoot 就是它自己，上面已经全看过了。）
        if isCard {
            var budget = elsewhereBudget
            var frameFolders: Set<String> = []
            /// 一个文件：能导的收进 videoFiles，导不了的记一笔。
            func take(_ url: URL) {
                let rel = relative(url)
                let ext = url.pathExtension.lowercased()
                // CinemaDNG：一帧一个 DNG，一个文件夹是一段 —— 摊进「视频」就散了。
                if ext == "dng", rel.range(of: #"^CINEMA/[^/]+/[^/]+$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                    let folder = (rel as NSString).deletingLastPathComponent
                    if frameFolders.insert(folder).inserted { leaveOnCard(folder) }
                    return
                }
                if photoExtensions.contains(ext) {
                    // 相机视频文件夹里的图是缩略图；别处的是照片，不导、可得说一声（不说的话看着像全导进来了）。
                    if rel.range(of: thumbnailPaths, options: [.regularExpression, .caseInsensitive]) == nil,
                       (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile != false {
                        strayPhotoCount += 1
                        if strayPhotoExamples.count < 3 { strayPhotoExamples.append(rel) }
                    }
                    return
                }
                guard videoExtensions.contains(ext) else { return }
                // 松下 P2：声音单独存成 MXF，一段只按画面数一次。
                if rel.range(of: "^CONTENTS/(AUDIO|PROXY|VOICE)/", options: [.regularExpression, .caseInsensitive]) != nil { return }
                guard let v = try? url.resourceValues(forKeys: Set(keys)) else {
                    if !problems.contains(rel) { problems.append(rel) }
                    return
                }
                guard v.isRegularFile == true else { return }
                if v.fileSize == 0 { emptyFiles.append(rel) }
                guard rel.range(of: cameraVideoPaths, options: [.regularExpression, .caseInsensitive]) != nil else {
                    leaveOnCard(rel)
                    return
                }
                videoFiles.append(CardFile(url: url, name: url.lastPathComponent, ext: url.pathExtension,
                                           size: Int64(v.fileSize ?? 0), modified: v.contentModificationDate,
                                           created: v.creationDate))
            }
            var tops: [URL] = []
            do {
                tops = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey])
            } catch {
                _ = readError(source, error)
            }
            for top in tops.sorted(by: { $0.path < $1.path }) where !top.lastPathComponent.hasPrefix(".") {
                let topName = top.lastPathComponent.uppercased()
                if ["DCIM", "$RECYCLE.BIN", "SYSTEM VOLUME INFORMATION"].contains(topName) { continue }
                guard (try? top.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                    take(top)
                    continue
                }
                let camera = cameraTopFolders.contains(topName)
                let walker = fm.enumerator(at: top, includingPropertiesForKeys: [.isRegularFileKey], options: [],
                                           errorHandler: readError)
                while let url = walker?.nextObject() as? URL {
                    if cancel?.isSet == true { throw ImportError.cancelled }
                    if !camera {
                        budget -= 1
                        if budget < 0 { break }
                    }
                    if url.lastPathComponent.hasPrefix(".") {
                        if url.hasDirectoryPath { walker?.skipDescendants() }
                    } else if url.hasDirectoryPath {
                        // SUB = 索尼的低码率代理，原片就在旁边的 CLIP 里，和 DCIM 里的 LRV 一样不算。
                        let proxies = camera && relative(url).range(of: "(M4ROOT|XDROOT)/SUB$",
                                                                    options: [.regularExpression, .caseInsensitive]) != nil
                        if proxies || (!camera && (walker?.level ?? 0) >= 4) { walker?.skipDescendants() }
                    } else {
                        take(url)
                    }
                }
            }
        }
        // 一个文件都没读到、又出了错：多半整张卡读不了（没给权限），整个报错。读到了一部分就照常出计划，
        // 读不出来的地方记在 scanProblems 里，确认框和导完都要提醒。
        if files.isEmpty, videoFiles.isEmpty, let firstError { throw firstError }

        // 目标文件夹现有的文件，按「第一个点之前」分桶，查某个名字有没有被占用。
        var destIndex: [String: [URL]] = [:]
        var existingInDest = 0
        if let contents = try? fm.contentsOfDirectory(at: destination, includingPropertiesForKeys: [.fileSizeKey]) {
            for url in contents where !url.lastPathComponent.hasPrefix(".") {
                destIndex[firstDotKey(url.lastPathComponent), default: []].append(url)
                // 我们自己建的「视频」子文件夹不算「已有 N 个文件」。
                if url.lastPathComponent != videoSubfolder { existingInDest += 1 }
            }
        }
        // 备份那边现有的文件（同样分桶）：选名字时两边都得空着（或者已经是这张）。
        var backupIndex: [String: [URL]]?
        var existingInBackup = 0
        if let backup {
            var index: [String: [URL]] = [:]
            if let contents = try? fm.contentsOfDirectory(at: backup.destination, includingPropertiesForKeys: [.fileSizeKey]) {
                for url in contents where !url.lastPathComponent.hasPrefix(".") {
                    index[firstDotKey(url.lastPathComponent), default: []].append(url)
                    if url.lastPathComponent != videoSubfolder { existingInBackup += 1 }
                }
            }
            backupIndex = index
        }
        /// 目标里属于这个名字的文件：IMG_0001.CR3 / IMG_0001.jpg / IMG_0001.xmp / IMG_0001.CR3.xmp。
        func occupants(of stem: String, in index: [String: [URL]]) -> [URL] {
            let lower = stem.lowercased() + "."
            return (index[firstDotKey(stem)] ?? []).filter { $0.lastPathComponent.lowercased().hasPrefix(lower) }
        }

        // 同一文件夹里同名的算一张（RAW+JPG）—— 和 listPhotos 配对规则一样，区分大小写。
        let groups = Dictionary(grouping: part == .videos ? [] : files) { $0.url.deletingPathExtension().path }
        var planned: Set<String> = []          // 这次已经分出去的名字（小写）
        var copies: [Copy] = []
        var alreadyThere: [(key: String, path: String)] = []
        var skippedImported = 0, skippedInDest = 0, renamedShots = 0
        var importedGone = 0
        var backupOwed = 0
        var conflictTargets: [String: String] = [:]
        var renamedWithPair = 0, unconfirmedHalves = 0, pairedShots = 0
        var renamedExample: String?
        var backupAfter: Set<String> = []
        var backupFromPrimary: [Copy] = []
        var backupAlready = 0, backupConflicts = 0
        var backupBytes: Int64 = 0
        var backupFiles = 0
        var previousFolders: [String: Int] = [:]
        var fingerprints: [URL: String] = [:]
        var digests: [URL: SHA256.Digest] = [:]
        var compared = 0
        func fingerprintOf(_ f: CardFile) throws -> String {
            if let cached = fingerprints[f.url] { return cached }
            let fp = try fingerprint(f.url, size: f.size)
            fingerprints[f.url] = fp
            return fp
        }
        /// 卡上这个文件和目标里那个是不是同一份：大小、头尾指纹先筛（便宜），都一样再整份 SHA-256 比。
        func sameContent(_ m: CardFile, _ url: URL) -> Bool {
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, Int64(size) == m.size,
                  let mine = try? fingerprintOf(m), let theirs = try? fingerprint(url, size: m.size), mine == theirs
            else { return false }
            compared += 1
            progress?("逐字节核对目标里已有的同名文件（第 \(compared) 个）…")
            let full: SHA256.Digest
            if let cached = digests[m.url] {
                full = cached
            } else {
                guard let d = try? sha256(of: m.url, cancel: cancel) else { return false }
                digests[m.url] = d
                full = d
            }
            guard let other = try? sha256(of: url, cancel: cancel) else { return false }
            return full == other
        }
        var identities: [URL: FrameIdentity?] = [:]
        var frameChecks = 0
        func identity(_ url: URL) -> FrameIdentity? {
            if let cached = identities[url] { return cached }
            let id = frameIdentity(of: url)
            identities[url] = id
            return id
        }
        /// 卡上这张的每个文件、目标里的另一半，文件头是不是同一帧：nil = 有一样读不到。
        func sameFrame(_ members: [CardFile], _ halves: [URL]) -> Bool? {
            frameChecks += 1
            if frameChecks % 50 == 1 { progress?("核对目标里同名的 RAW / JPG 是不是同一帧（第 \(frameChecks) 张）…") }
            var ids: [FrameIdentity] = []
            for url in members.map(\.url) + halves {
                guard let id = identity(url) else { return nil }
                ids.append(id)
            }
            return ids.allSatisfy { $0 == ids[0] }
        }
        /// 占着某个名字的文件分一分：这张本身（内容整份一样）、同一帧的另一半候选、.xmp、不相干的。
        func examine(_ stem: String, _ taken: [URL], _ members: [CardFile], kind: Bool?)
            -> (identical: Set<String>, halves: [URL], foreign: Bool, sidecar: Bool) {
            var identical: Set<String> = []     // 已经在的成员（原文件名）
            var halves: [URL] = []              // 同主名（大小写也一样）的另一类：可能是同一帧的另一半
            var foreign = false, sidecar = false
            for url in taken {
                let name = url.lastPathComponent.lowercased()
                if let m = members.first(where: { (stem + "." + $0.ext).lowercased() == name }), sameContent(m, url) {
                    identical.insert(m.name)
                } else if url.pathExtension.lowercased() == "xmp" {
                    sidecar = true
                } else if let kind, url.deletingPathExtension().lastPathComponent == stem,
                          pairKind(url.pathExtension) == !kind {
                    halves.append(url)
                } else {
                    foreign = true
                }
            }
            return (identical, halves, foreign, sidecar)
        }
        /// 备份里这个名字能不能用：空着、已经是这张、或者是文件头确认了的另一半。能用时返回备份里已经有的成员。
        func backupFits(_ stem: String, _ members: [CardFile], kind: Bool?) -> Set<String>? {
            guard let backupIndex else { return [] }
            let taken = occupants(of: stem, in: backupIndex)
            if taken.isEmpty { return [] }
            let e = examine(stem, taken, members, kind: kind)
            if e.foreign { return nil }
            let missing = members.filter { !e.identical.contains($0.name) }
            if missing.isEmpty { return e.identical }
            var paired = false
            if !e.halves.isEmpty {
                guard sameFrame(members, e.halves) == true else { return nil }
                paired = true
            }
            if e.sidecar && !paired { return nil }
            return e.identical
        }

        /// 以前导进来的那一份还在账本记的位置、大小也对（只看大小：几千张整份比要很久）。
        func stillThere(_ entry: Ledger.Entry?, size: Int64) -> Bool {
            var info = stat()
            guard let entry, stat(entry.dest, &info) == 0 else { return false }
            return info.st_size == size
        }
        /// 上次备份没写成、到现在备份里那个位置还是没有（备份盘没插上也算没有）。
        func stillOwed(_ entry: Ledger.Entry?, size: Int64) -> Bool {
            guard let path = entry?.owes else { return false }
            var info = stat()
            return stat(path, &info) != 0 || info.st_size != size
        }
        for groupKey in groups.keys.sorted() {
            if cancel?.isSet == true { throw ImportError.cancelled }
            let members = groups[groupKey]!.sorted { $0.name < $1.name }

            // 1. 账本：这张的每个文件都导过 → 默认跳过。读不出指纹的当没导过（后面复制会报错）。
            var ledgerKeys: [String?] = []
            for m in members {
                if ledger.mightContain(name: m.name, size: m.size), let fp = try? fingerprintOf(m) {
                    let key = Ledger.key(name: m.name, size: m.size, fingerprint: fp)
                    ledgerKeys.append(ledger.entry(for: key) == nil ? nil : key)
                } else {
                    ledgerKeys.append(nil)
                }
            }
            //    勾了重导也数以前导到了哪：换了一天勾重导去「补备份」会整张再导进新文件夹，确认框要说出原来那个（审查发现）。
            if ledgerKeys.allSatisfy({ $0 != nil }) {
                for key in ledgerKeys.compactMap({ $0 }) {
                    if let dest = ledger.entry(for: key)?.dest {
                        previousFolders[URL(fileURLWithPath: dest).deletingLastPathComponent().path, default: 0] += 1
                    }
                }
                // 这次跳过、或者这次不备份，就没人补它了。
                if !includeImported || backup == nil,
                   zip(ledgerKeys, members).contains(where: { key, m in stillOwed(key.flatMap(ledger.entry(for:)), size: m.size) }) {
                    backupOwed += 1
                }
                if !includeImported {
                    skippedImported += 1
                    if !zip(ledgerKeys, members).allSatisfy({ key, m in stillThere(key.flatMap(ledger.entry(for:)), size: m.size) }) {
                        importedGone += 1
                    }
                    continue
                }
            }
            if part == .videosAlone {
                // 照理这里每一张都在账本上（有没导过的就会有照片那一段）。查不到的（指纹读不出来）不能当它不存在。
                if !ledgerKeys.allSatisfy({ $0 != nil }) { _ = readError(members[0].url, ImportError.unreadable(members[0].name)) }
                continue
            }

            // 2. 目标文件夹：找一个能用的名字。原名先试；被别的照片占了就 _2、_3……
            //    · 占着这个名字的全是「这张本身、内容整份一样」→ 已经在了，缺哪个补哪个；
            //    · 有不相干的文件（别的照片、只剩 .xmp 的、坏掉的旧副本）→ 这个名字不能用，换下一个。
            let baseStem = members[0].url.deletingPathExtension().lastPathComponent
            // 这张全是 RAW（true）或全是 JPG 这一类（false）时，目标里同主名的另一类可能是它的另一半。
            let kinds = Set(members.map { pairKind($0.ext) })
            var memberKind: Bool?
            if kinds.count == 1, let only = kinds.first { memberKind = only }
            var n = 1
            // backupDone：备份里已经有的成员；nil = 备份里这个名字被别的文件占着（主目标里已经有了、改不了名）。
            var chosen: (stem: String, missing: [CardFile], paired: Bool, backupDone: Set<String>?)?
            var baseUnconfirmed = false
            while chosen == nil, n < 10_000 {
                if cancel?.isSet == true { throw ImportError.cancelled }
                let stem = n == 1 ? baseStem : "\(baseStem)_\(n)"
                n += 1
                if planned.contains(stem.lowercased()) { continue }
                let taken = occupants(of: stem, in: destIndex)
                var missing = members
                var paired = false
                if !taken.isEmpty {
                    let e = examine(stem, taken, members, kind: memberKind)
                    if e.foreign { continue }
                    missing = members.filter { !e.identical.contains($0.name) }
                    if !missing.isEmpty {
                        // RAW、JPG 分卡存：目标里同主名只有另一类。文件头说是同一帧才补在旁边、不改名；读不全（nil）
                        // 或者对不上，都当成别的照片，换下一个名字（两台同号机身的 RAW、JPG 不能拼成一张）。
                        if !e.halves.isEmpty {
                            let same = sameFrame(members, e.halves)
                            if same == nil, stem == baseStem { baseUnconfirmed = true }
                            guard same == true else { continue }
                            paired = true
                        }
                        // 补缺的文件不往一个已经有 .xmp 的名字上挂：那份 xmp 不一定是这张的。文件头确认了的另一半
                        // 旁边的 .xmp 就是这一帧的（Lightroom 给 RAW 写的那份），放行。
                        if e.sidecar && !paired { continue }
                    }
                }
                // 备份：两边用同一个名字。要新复制的，名字在备份里也得能用，不然换一个两边都空着的；
                // 主目标里已经都有了的，名字改不了 —— 备份里被占着就记成「没法备份」。
                let fit = backupFits(stem, members, kind: memberKind)
                if fit == nil && !missing.isEmpty { continue }
                chosen = (stem, missing, paired, fit)
            }
            if cancel?.isSet == true { throw ImportError.cancelled }
            guard let chosen else { continue }
            planned.insert(chosen.stem.lowercased())

            let present = members.filter { m in !chosen.missing.contains(where: { $0.url == m.url }) }
            for m in present {
                let target = destination.appendingPathComponent(chosen.stem + "." + m.ext)
                if let fp = try? fingerprintOf(m) {
                    alreadyThere.append((Ledger.key(name: m.name, size: m.size, fingerprint: fp), target.path))
                }
            }
            // 备份：这张的每个文件在备份里都该有一份（同一个名字）。新复制的等主目标校验过再备份；主目标里
            // 早就有的从主目标那份补。
            if let backup, backupIndex != nil {
                if let done = chosen.backupDone {
                    backupAlready += done.count
                    for m in members where !done.contains(m.name) {
                        let name = chosen.stem + "." + m.ext
                        let primaryTarget = destination.appendingPathComponent(name)
                        backupBytes += m.size
                        backupFiles += 1
                        if chosen.missing.contains(where: { $0.url == m.url }) {
                            backupAfter.insert(primaryTarget.path)
                        } else {
                            backupFromPrimary.append(Copy(source: primaryTarget,
                                                          target: backup.destination.appendingPathComponent(name),
                                                          size: m.size, modified: m.modified, created: m.created,
                                                          originalName: m.name, shot: groupKey))
                        }
                    }
                } else {
                    backupConflicts += 1
                    for m in members {
                        let name = chosen.stem + "." + m.ext
                        conflictTargets[destination.appendingPathComponent(name).path] =
                            backup.destination.appendingPathComponent(name).path
                    }
                }
            }
            if chosen.missing.isEmpty {
                skippedInDest += 1
                continue
            }
            if chosen.stem != baseStem {
                renamedShots += 1
                if renamedExample == nil { renamedExample = chosen.stem }
                if kinds.contains(true) && kinds.contains(false) { renamedWithPair += 1 }
                if baseUnconfirmed { unconfirmedHalves += 1 }
            }
            if chosen.paired { pairedShots += 1 }
            for m in chosen.missing {
                copies.append(Copy(source: m.url, target: destination.appendingPathComponent(chosen.stem + "." + m.ext),
                                   size: m.size, modified: m.modified, created: m.created,
                                   originalName: m.name, shot: groupKey))
            }
        }

        // 视频：每个文件自己一条（不和同名的照片、别的视频配对），名字只和「视频」文件夹里的比。
        let videoFolder = destination.appendingPathComponent(videoSubfolder, isDirectory: true)
        let backupVideoFolder = backup?.destination.appendingPathComponent(videoSubfolder, isDirectory: true)
        func fileIndex(_ folder: URL) -> [String: URL] {
            // 是个替身就当里面没东西：别把它指到的别处的文件当成「已经有了」记进账本（导的时候 makeVideoFolder 会挡）。
            guard videoFolderProblem(folder) == nil else { return [:] }
            var index: [String: URL] = [:]
            for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
                index[url.lastPathComponent.lowercased()] = url
            }
            return index
        }
        let planVideos = includeVideos && part != .photos
        if planVideos, !videoFiles.isEmpty { videoPlan.folderIssue = videoFolderProblem(videoFolder) }
        let videoIndex = planVideos ? fileIndex(videoFolder) : [:]
        let backupVideoIndex = planVideos ? backupVideoFolder.map(fileIndex) : nil
        var plannedVideos: Set<String> = []
        /// 「视频」里叫 原名 或 原名_N 的：这个视频可能早就用其中一个名字导进来了。
        func sameNameVideos(_ stem: String, _ ext: String) -> [(key: String, value: URL)] {
            let head = stem.lowercased(), tail = "." + ext.lowercased()
            return videoIndex.filter { name, _ in
                guard name.hasPrefix(head), name.hasSuffix(tail), name.count >= head.count + tail.count else { return false }
                let middle = name.dropFirst(head.count).dropLast(tail.count)
                return middle.isEmpty || (middle.first == "_" && middle.count > 1 && middle.dropFirst().allSatisfy(\.isNumber))
            }.sorted { $0.key < $1.key }
        }
        for v in videoFiles.sorted(by: { $0.url.path < $1.url.path }) {
            if cancel?.isSet == true { throw ImportError.cancelled }
            if ledger.mightContain(name: v.name, size: v.size), let fp = try? fingerprintOf(v),
               let entry = ledger.entry(for: Ledger.key(name: v.name, size: v.size, fingerprint: fp)) {
                // 「以前导到了哪」说的是那一天的文件夹，不是里面的「视频」——「改成导进那个文件夹」选了它会变成 视频/视频。
                var folder = URL(fileURLWithPath: entry.dest).deletingLastPathComponent()
                if folder.lastPathComponent == videoSubfolder { folder = folder.deletingLastPathComponent() }
                previousFolders[folder.path, default: 0] += 1
                if !includeImported || backup == nil, stillOwed(entry, size: v.size) { videoPlan.backupOwed += 1 }
                if !includeImported {
                    videoPlan.skippedImported += 1
                    if !stillThere(entry, size: v.size) { videoPlan.importedGone += 1 }
                    continue
                }
            }
            videoPlan.newCount += 1
            videoPlan.newBytes += v.size
            guard planVideos else { continue }

            let stem = v.url.deletingPathExtension().lastPathComponent
            /// 备份里这个名字：true = 已经是这个视频；false = 空着；nil = 是别的文件。
            func backupState(_ name: String) -> Bool? {
                guard let other = backupVideoIndex?[name.lowercased()] else { return false }
                return sameContent(v, other) ? true : nil
            }
            // 先看是不是已经在了（原名、原名_N 都看），再给它找新名字：以前因为备份里撞名改成 _2 的，换一块备份盘以后
            // 原名两边都空着 —— 只从原名往后试的话，会把几十 GB 的视频再复制一份。
            // inBackup 同上；nil 只会是主目标里已经有了、改不了名的。
            var chosen: (name: String, present: Bool, inBackup: Bool?)?
            if let there = sameNameVideos(stem, v.ext).first(where: {
                !plannedVideos.contains($0.key) && sameContent(v, $0.value)
            }) {
                let name = there.value.lastPathComponent
                chosen = (name, true, backupState(name))
            }
            var n = 1
            while chosen == nil, n < 10_000 {
                if cancel?.isSet == true { throw ImportError.cancelled }
                let name = (n == 1 ? stem : "\(stem)_\(n)") + "." + v.ext
                n += 1
                // 在「视频」里有的都不是这个视频（上面比过了），名字不能用；备份里是别的文件也不行，换一个两边都空着的。
                if plannedVideos.contains(name.lowercased()) || videoIndex[name.lowercased()] != nil { continue }
                guard let inBackup = backupState(name) else { continue }
                chosen = (name, false, inBackup)
            }
            if cancel?.isSet == true { throw ImportError.cancelled }
            guard let chosen else { continue }
            plannedVideos.insert(chosen.name.lowercased())
            let target = videoFolder.appendingPathComponent(chosen.name)
            if chosen.present {
                videoPlan.skippedInDest += 1
                if let fp = try? fingerprintOf(v) {
                    videoPlan.alreadyThere.append((Ledger.key(name: v.name, size: v.size, fingerprint: fp), target.path))
                }
            } else {
                videoPlan.copies.append(Copy(source: v.url, target: target, size: v.size, modified: v.modified,
                                             created: v.created, originalName: v.name, shot: v.url.path, isVideo: true))
                if chosen.name != v.name {
                    videoPlan.renamed += 1
                    if videoPlan.renamedExample == nil { videoPlan.renamedExample = chosen.name }
                }
            }
            if let backupVideoFolder {
                switch chosen.inBackup {
                case true?: backupAlready += 1
                case nil:
                    backupConflicts += 1
                    conflictTargets[target.path] = backupVideoFolder.appendingPathComponent(chosen.name).path
                case false?:
                    backupBytes += v.size
                    backupFiles += 1
                    if chosen.present {
                        backupFromPrimary.append(Copy(source: target,
                                                      target: backupVideoFolder.appendingPathComponent(chosen.name),
                                                      size: v.size, modified: v.modified, created: v.created,
                                                      originalName: v.name, shot: v.url.path, isVideo: true))
                    } else {
                        backupAfter.insert(target.path)
                    }
                }
            }
        }

        let folders = previousFolders.sorted { $0.value > $1.value }.map(\.key)
        // 以前导到的那个文件夹不在：盘没插上（/Volumes/<名字> 没挂）和文件夹真没了，说法不一样。
        let previousMissing = folders.first.map { !isDirectory(URL(fileURLWithPath: $0)) } ?? false
        let previousOffline = previousMissing ? folders.first.flatMap(offlineVolumeName(for:)) : nil
        // 确认这一刻导入位置 / 备份根目录在哪块盘上（开始导之前再比一次）。
        let mustExistVolume = mustExist.flatMap(volumeIdentity(of:))
        let backupVolume = backup?.mustExist.flatMap(volumeIdentity(of:))
        return Plan(source: source, sourceName: source.lastPathComponent, destination: destination,
                    mustExist: mustExist,
                    copies: copies, alreadyThere: alreadyThere,
                    cardShots: groups.count, cardFiles: files.count,
                    skippedImported: skippedImported, importedGone: importedGone,
                    previousFolders: folders,
                    previousFolderGone: previousMissing && previousOffline == nil,
                    previousVolumeOffline: previousOffline,
                    skippedInDest: skippedInDest, renamedShots: renamedShots,
                    renamedWithPair: renamedWithPair, renamedExample: renamedExample,
                    unconfirmedHalves: unconfirmedHalves, pairedShots: pairedShots,
                    videoCount: videoFiles.count, videos: videoPlan,
                    backupOwed: backupOwed, emptyFiles: emptyFiles.sorted(),
                    strayPhotoCount: strayPhotoCount, strayPhotoExamples: strayPhotoExamples,
                    otherCount: others.count, otherExamples: Array(others.prefix(3)),
                    scanProblems: problems,
                    includeImported: includeImported, existingInDest: existingInDest,
                    freeBytes: freeBytes(near: destination),
                    backup: backup.map { b in
                        Plan.Backup(destination: b.destination, mustExist: b.mustExist,
                                    afterPrimary: backupAfter, fromPrimary: backupFromPrimary,
                                    alreadyBackedUp: backupAlready, conflicts: backupConflicts,
                                    existingInBackup: existingInBackup,
                                    totalBytes: backupBytes, fileCount: backupFiles,
                                    freeBytes: freeBytes(near: b.destination),
                                    sameVolume: sameVolume(destination, b.destination),
                                    mustExistVolume: backupVolume,
                                    conflictTargets: conflictTargets)
                    },
                    mustExistVolume: mustExistVolume)
    }

    /// 两个位置在不在同一块盘上（还不存在的往上找存在的那一级）。
    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        var sa = stat(), sb = stat()
        guard stat(existingAncestor(of: a).path, &sa) == 0, stat(existingAncestor(of: b).path, &sb) == 0 else { return false }
        return sa.st_dev == sb.st_dev
    }

    // MARK: 执行

    /// 照计划复制。`progress(已完成文件数, 已复制字节)` 从后台线程来，最多每 `progressInterval` 秒一次。
    /// 按「张」走：一张照片的几个文件（RAW+JPG）先一起看目标名字还空不空，空着才开始复制。
    /// 有第二份备份时，主目标的每个文件校验过就从主目标那份再写一份到备份盘；备份出问题只停备份、照实报。
    /// `backupFault`：测试用（第 N 次备份当成这个错误），平常不传。
    static func execute(_ plan: Plan, ledgerURL: URL, cancel: AnalysisEngine.CancelFlag,
                        progressInterval: TimeInterval = 0.1, overlap: Int = 3,
                        backupFault: ((Int) -> ImportError?)? = nil,
                        progress: @escaping (Int, Int64) -> Void) -> Outcome {
        let fm = FileManager.default
        let start = Date()
        var outcome = Outcome()
        outcome.scanProblems = plan.scanProblems
        outcome.plannedFiles = plan.fileCount
        outcome.destination = plan.destination
        outcome.videosLeftOut = plan.videos.leftOut
        outcome.videosOutside = plan.videos.outsideCount
        outcome.videosOutsideExample = plan.videos.outsideExample
        outcome.videosOutsideTops = plan.videos.outsideTops
        func finish() -> Outcome {
            var done = outcome
            done.elapsed = Date().timeIntervalSince(start)
            return done
        }

        // 外接盘上的导入位置 / 选的已有文件夹，确认之后被拔掉、删掉了：不导（往上找存在的那一级会落到系统盘）。
        if let must = plan.mustExist, !isDirectory(must) {
            outcome.aborted = "导入位置 \(displayPath(must)) 不见了（盘拔掉了？），没导"
            return finish()
        }
        // 确认之后那块盘换了：排队时盘被拔、网络共享断了，原路径上留下系统盘上的空文件夹 —— isDirectory 照样过（审查发现）。
        if let must = plan.mustExist, let want = plan.mustExistVolume, volumeIdentity(of: must) != want {
            outcome.aborted = "导入位置 \(displayPath(must)) 已经不在原来那块盘上了（盘拔掉了、共享断了？），没导"
            return finish()
        }
        if let free = freeBytes(near: plan.destination), free < plan.totalBytes + spaceMargin {
            outcome.aborted = "空间不够：要 \(BatchStore.sizeText(plan.totalBytes))，只剩 \(BatchStore.sizeText(free))"
            return finish()
        }
        // 目标落在卡里面（或者把卡当成了目标）：一个都不写，连文件夹都不建。目标还不存在就拿存在的那一级比。
        if isWithin(existingAncestor(of: plan.destination), plan.source) || isWithin(plan.source, plan.destination) {
            outcome.aborted = "目标文件夹和存储卡重叠了，不导入"
            return finish()
        }
        do {
            if plan.mustExist == nil {
                try fm.createDirectory(at: plan.destination, withIntermediateDirectories: true)
            } else if !isDirectory(plan.destination) {
                // 只在已经在的那一级下面建一层（yyyyMMdd），不连上级一起建。
                try fm.createDirectory(at: plan.destination, withIntermediateDirectories: false)
            }
        } catch {
            outcome.aborted = "建不了目标文件夹 \(displayPath(plan.destination))：\(describe(error))"
            return finish()
        }

        var ledger = Ledger.load(from: ledgerURL, backupCorrupt: true)
        // 主目标里早就有、这次还要从它补备份的（fromPrimary）：补成了再记。半路取消了就不记 —— 下次插卡它还算
        // 「目标里已经有、备份里缺」，接着补；先记了的话下次整张按「导入过」跳过，备份永远缺它（审查发现）。
        // 主目标里的路径 → 它在备份里该在的路径。
        let repairTargets = Dictionary((plan.backup?.fromPrimary ?? []).map { ($0.source.path, $0.target.path) },
                                       uniquingKeysWith: { first, _ in first })
        var repairKeys: [String: String] = [:]      // 主目标里的路径 → 账本 key
        for (key, path) in plan.alreadyThere + plan.videos.alreadyThere {
            if repairTargets[path] != nil {
                repairKeys[path] = key
                continue
            }
            // 开着备份、又不用补的：要么备份里已经有了，要么那个名字被别的文件占着（没法备份）。
            var note = Ledger.BackupNote.keep
            if let backup = plan.backup { note = backup.conflictTargets[path].map { .owed($0) } ?? .done }
            ledger.record(key, dest: path, backup: note)
        }

        // 一张照片的几个文件（plan 里挨着放）。
        var shots: [[Copy]] = []
        for copy in plan.copies {
            if let last = shots.last?.first, last.shot == copy.shot {
                shots[shots.count - 1].append(copy)
            } else {
                shots.append([copy])
            }
        }
        // 照片全部在前、视频在后（视频动辄几十 GB：半路停了，照片已经都在了）。一个视频一条。
        shots += plan.videos.copies.map { [$0] }
        // 「视频」子文件夹：轮到第一个视频才建。建不了、被一个文件 / 替身占着 → 只有视频不导，照片照常。
        var videoStop: String?
        var videoFolderReady = false
        var backupVideoStop: String?
        var backupVideoFolderReady = false

        let meter = ProgressMeter(interval: progressInterval, report: progress)
        /// 整个停下来了（盘满、连着失败）：读卡那条线程看到就不再往下读。
        let halt = AnalysisEngine.CancelFlag()
        var photosSettled = 0       // 照片这一半走完了几个文件（导进来的、没导成的都算；取消丢掉的不算）
        var droppedByCancel = false
        var copiedShots: Set<String> = []
        var readFailures = 0, writeFailures = 0
        var lastLedgerSave = Date()

        // 第二份备份：主目标那份校验过以后，从主目标再走一遍 copyOne（同样 .part + SHA-256、绝不覆盖）。
        // 备份盘出问题（拔了、满了、写不进去）只停备份、照实报，主目标照常导完 —— 下面那些停法只盯卡和主目标。
        var backupStop: String?
        var backupWriteFailures = 0
        var backupAttempts = 0
        if let backup = plan.backup {
            outcome.backupDestination = backup.destination
            outcome.backupPlannedFiles = backup.fileCount
            outcome.backupConflicts = backup.conflicts
            backupStop = prepareBackup(backup, for: plan)
        }
        /// 备份一个文件。false = 用户取消了。
        func backupOne(_ copy: Copy) -> Bool {
            guard let backup = plan.backup, backupStop == nil else { return true }
            if !isDirectory(backup.destination) {
                backupStop = "备份盘找不到了，被拔掉了？"
                return true
            }
            let folder = copy.folder(in: backup.destination)
            if copy.isVideo {
                if !backupVideoFolderReady {
                    backupVideoFolderReady = true
                    backupVideoStop = makeVideoFolder(folder)
                }
                if let why = backupVideoStop {
                    outcome.backupFailed.append(Failure(name: copy.originalName,
                                                        reason: why.replacingOccurrences(of: "目标", with: "备份")))
                    return true
                }
            }
            backupAttempts += 1
            do {
                if let fault = backupFault?(backupAttempts) { throw fault }
                _ = try copyOne(copy, into: folder, cancel: cancel, onBytes: meter.add(bytes:))
                outcome.backupCopiedFiles += 1
                backupWriteFailures = 0
            } catch ImportError.cancelled {
                return false
            } catch let error as ImportError {
                // 原因里的「目标」说的是备份盘（「备份盘满了」「备份里已经有 X，没覆盖」）。
                let reason = error.shortReason.replacingOccurrences(of: "目标", with: "备份")
                outcome.backupFailed.append(Failure(name: copy.originalName, reason: reason))
                switch error {
                case .diskFull:
                    backupStop = "备份盘满了"
                case .unsafePath:
                    backupStop = error.shortReason
                case .writeFailed, .readFailed, .verifyFailed, .sizeMismatch:
                    backupWriteFailures += 1
                    if backupWriteFailures >= 3 {
                        backupStop = "备份连续 \(backupWriteFailures) 个文件没写成（\(error.shortReason)），停了备份"
                    }
                case .targetExists, .unreadable, .cancelled:
                    break
                }
            } catch {
                outcome.backupFailed.append(Failure(name: copy.originalName, reason: describe(error)))
            }
            return true
        }

        /// 停下，后面的都不导了。
        func abort(_ why: String) {
            if outcome.aborted == nil { outcome.aborted = why }
            halt.set()
        }
        /// 一个文件有了结果：记数、隔一会儿存一次账本。
        func finished(_ copy: Copy) {
            if !copy.isVideo { photosSettled += 1 }
            // 最多 20 秒存一次账本：中途崩了，下次也知道哪些已经导过。按文件数存的话，账本几万条
            // （几 MB）时一次导入要反复写几百 MB。丢几条也无妨：导进同一个文件夹时整份比对照样认得出。
            if Date().timeIntervalSince(lastLedgerSave) >= 20 {
                try? ledger.merge(into: ledgerURL)
                lastLedgerSave = Date()
            }
            meter.addFile()
        }
        /// 没导成：记一笔，连着失败多了、盘满了就停。
        func fail(_ copy: Copy, _ error: Error) {
            guard let error = error as? ImportError else {
                outcome.failed.append(Failure(name: copy.originalName, reason: describe(error)))
                readFailures += 1
                return
            }
            outcome.failed.append(Failure(name: copy.originalName, reason: error.shortReason))
            switch error {
            case .diskFull:
                abort("目标盘满了（\(displayPath(plan.destination))）")
            case .writeFailed:
                writeFailures += 1
                if writeFailures >= 3 { abort("连续 \(writeFailures) 个文件\(error.shortReason)，停下了") }
            case .readFailed, .verifyFailed, .sizeMismatch:
                readFailures += 1
                if readFailures >= 8 { abort("连续 \(readFailures) 个文件读不出来，停下了（存储卡坏了或被拔掉？）") }
            case .unsafePath:
                abort(error.shortReason)
            case .targetExists, .unreadable, .cancelled:
                break      // 同名冲突不算读卡出错
            }
        }
        /// 后半段（校验、改名、备份、记账），一条线程上按读卡的先后来。上面这些计数、outcome、账本只有它动。
        func handle(_ event: CopyEvent) {
            switch event {
            case .lost:
                if !halt.isSet { abort("存储卡「\(plan.sourceName)」不见了（被拔掉了？）") }
            case .skipped(let members, let why):
                if halt.isSet { return }
                for m in members {
                    outcome.failed.append(Failure(name: m.originalName, reason: why))
                    finished(m)
                }
            case .failed(let copy, let error):
                if halt.isSet { return }
                fail(copy, error)
                if !halt.isSet { finished(copy) }
            case .staged(let staged):
                let copy = staged.copy
                let toBackup = backupStop == nil && plan.backup?.afterPrimary.contains(copy.target.path) == true
                // 取消了：已经整份拷完的小文件花不到一秒就能校验完，留下；几 GB 的、还要再写一份备份的不等了，下次重导。
                let small = copy.size <= quickSettleLimit
                if halt.isSet || (cancel.isSet && (!small || toBackup)) {
                    discard(staged)
                    if !halt.isSet { droppedByCancel = true }
                    return
                }
                do {
                    let done = try settle(staged, cancel: small ? nil : cancel)
                    outcome.copiedFiles += 1
                    outcome.copiedBytes += copy.size
                    outcome.records.append(Record(source: copy.source.path, target: copy.target.path, size: copy.size,
                                                  sha256: done.sha256, at: Date()))
                    if copy.isVideo { outcome.copiedVideos += 1 } else { copiedShots.insert(copy.shot) }
                    if copy.isVideo, copy.target.lastPathComponent != copy.originalName {
                        outcome.renamedVideos += 1
                        if outcome.renamedVideoExample == nil { outcome.renamedVideoExample = copy.target.lastPathComponent }
                    }
                    readFailures = 0
                    writeFailures = 0
                    var note = Ledger.BackupNote.keep
                    if plan.backup != nil { note = .done }      // 不在 afterPrimary 里 = 备份里本来就有
                    if let backup = plan.backup, backup.afterPrimary.contains(copy.target.path) {
                        let second = Copy(source: copy.target,
                                          target: copy.folder(in: backup.destination)
                                              .appendingPathComponent(copy.target.lastPathComponent),
                                          size: copy.size, modified: copy.modified, created: copy.created,
                                          originalName: copy.originalName, shot: copy.shot, isVideo: copy.isVideo)
                        let before = outcome.backupCopiedFiles
                        if !backupOne(second) {
                            // 取消落在这个文件的备份上：主目标那份好好的，第二份没写成 —— 不记账本。下次插卡导进同一个
                            // 文件夹时它算「目标里已经有」，只从主目标补备份（记了的话整张按「导入过」跳过，备份永远缺它）。
                            droppedByCancel = true
                            if !copy.isVideo { photosSettled += 1 }
                            return
                        }
                        outcome.records[outcome.records.count - 1].backedUp = outcome.backupCopiedFiles > before
                        if outcome.backupCopiedFiles == before { note = .owed(second.target.path) }
                    }
                    // 账本记在备份之后（备份盘满了、拔了这类没写成的照旧记，记上「备份欠着」；只有取消不记）。
                    if let key = done.key { ledger.record(key, dest: copy.target.path, backup: note) }
                } catch ImportError.cancelled {
                    droppedByCancel = true
                    return
                } catch {
                    fail(copy, error)
                }
                if !halt.isSet { finished(copy) }
            }
        }

        // 前半段（读卡、写 .part）在这条线程上，后半段另一条：校验这一个的时候已经在读下一个。最多攒 overlap 个没校验的；
        // 0 = 一个做完才读下一个（回归里要钉死先后的那几条用）。
        progress(0, 0)
        let line = HandoffQueue<CopyEvent>(limit: overlap)
        let settling = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: settling) {
            while let event = line.next() {
                handle(event)
                line.finishOne()
            }
        }
        func hand(_ event: CopyEvent) {
            line.push(event)
            if overlap == 0 { line.waitUntilIdle() }
        }
        var cutShort = false
        shotLoop: for members in shots {
            let isVideo = members.first?.isVideo == true
            if cancel.isSet { cutShort = true; break }
            if halt.isSet { break }
            // 卡被拔了：后面每个都会失败，别刷出几百条错误。
            if !fm.fileExists(atPath: plan.source.path) {
                hand(.lost)
                break
            }
            if isVideo {
                if !videoFolderReady {
                    videoFolderReady = true
                    videoStop = makeVideoFolder(plan.destination.appendingPathComponent(videoSubfolder, isDirectory: true))
                }
                if let why = videoStop {
                    hand(.skipped(members, why))
                    continue
                }
            }
            // 计划之后目标里冒出了同名文件（同一个文件夹刚导过另一张卡、别的程序写进来）：整张不导，
            // 也不覆盖 —— 只跳冲突的那一个会把 RAW 和 JPG 拆到两张不同的照片下（审查发现）。
            // 用 lstat 看（entryExists）：悬空的符号链接 fileExists 看不见，到改名那一步才撞上，就拆开了。
            if let clash = members.first(where: { entryExists($0.target) }) {
                hand(.skipped(members, "目标里突然有了同名的 \(clash.target.lastPathComponent)，整张没导、没覆盖"))
                continue
            }
            for copy in members {
                if cancel.isSet { cutShort = true; break shotLoop }
                if halt.isSet { break shotLoop }
                do {
                    hand(.staged(try stage(copy, into: copy.folder(in: plan.destination), cancel: cancel,
                                           onBytes: meter.add(bytes:))))
                } catch ImportError.cancelled {
                    cutShort = true
                    break shotLoop
                } catch {
                    hand(.failed(copy, error))
                }
            }
        }
        line.close()
        settling.wait()
        // 从这里起又只有这一条线程了。
        outcome.cancelled = outcome.aborted == nil && (cutShort || droppedByCancel)
        // 照片一个不落地走完了（后面只剩视频）：视频停在半路，照片照样能打开、分析。
        outcome.photosDone = photosSettled == plan.copies.count
        // 主目标里早就有、备份里还没有的：从主目标那份补到备份（不读卡）。
        if !outcome.cancelled, let backup = plan.backup {
            for copy in backup.fromPrimary {
                if backupStop != nil { break }
                let before = outcome.backupCopiedFiles
                if cancel.isSet || !backupOne(copy) {
                    outcome.cancelled = true
                    break
                }
                if let key = repairKeys.removeValue(forKey: copy.source.path) {
                    ledger.record(key, dest: copy.source.path,
                                  backup: outcome.backupCopiedFiles > before ? .done : .owed(copy.target.path))
                }
            }
            let bfd = open(backup.destination.path, O_RDONLY)
            if bfd >= 0 { _ = fcntl(bfd, F_FULLFSYNC); close(bfd) }
        }
        // 补备份没轮到、没写成（备份盘满了、拔了）而不是取消的：照旧记（主目标那份在，提醒里说怎么补）。
        if !outcome.cancelled {
            for (path, key) in repairKeys {
                ledger.record(key, dest: path, backup: repairTargets[path].map { .owed($0) } ?? .keep)
            }
        }
        outcome.backupAborted = backupStop
        // 一次 F_FULLFSYNC 把盘的写缓存刷下去 —— 用户看到「导入完成」可能马上就去格式化存储卡。
        let fd = open(plan.destination.path, O_RDONLY)
        if fd >= 0 { _ = fcntl(fd, F_FULLFSYNC); close(fd) }
        try? ledger.merge(into: ledgerURL)
        outcome.copiedShots = copiedShots.count
        var renamed: [String: String] = [:]     // 张 → 新主名
        for copy in plan.copies where copiedShots.contains(copy.shot) {
            let newStem = copy.target.deletingPathExtension().lastPathComponent
            if newStem != (copy.originalName as NSString).deletingPathExtension { renamed[copy.shot] = newStem }
        }
        outcome.renamedShots = renamed.count
        outcome.renamedExample = renamed.values.sorted().first
        releaseCopyBuffers()
        outcome.manifest = ImportManifest.write(outcome.records, card: plan.sourceName, dataDir: ledgerURL.deletingLastPathComponent())
        meter.report()
        return finish()
    }

    /// 取消以后还值得花时间校验完的大小（内置盘、移动 SSD 上都在一秒上下）。
    private static let quickSettleLimit: Int64 = 256 << 20

    /// 读卡那条线程交给后半段的一件事。
    private enum CopyEvent {
        case staged(Staged)
        case failed(Copy, Error)
        /// 整张没导（目标里冒出同名的、「视频」文件夹建不了）：不算读卡 / 写盘出错。
        case skipped([Copy], String)
        /// 卡不见了。
        case lost
    }

    /// 进度：字节从读卡那条线程来，文件数从校验那条来，报的时候一次一个。
    private final class ProgressMeter: @unchecked Sendable {
        private let lock = NSLock()
        private let interval: TimeInterval
        private let callback: (Int, Int64) -> Void
        private var bytes: Int64 = 0
        private var files = 0
        private var last = Date.distantPast

        init(interval: TimeInterval, report: @escaping (Int, Int64) -> Void) {
            self.interval = interval
            callback = report
        }

        func add(bytes delta: Int64) {
            lock.lock()
            defer { lock.unlock() }
            bytes += delta
            let now = Date()
            guard now.timeIntervalSince(last) >= interval else { return }
            last = now
            callback(files, bytes)
        }

        func addFile() {
            lock.lock()
            defer { lock.unlock() }
            files += 1
            callback(files, bytes)
        }

        func report() {
            lock.lock()
            defer { lock.unlock() }
            callback(files, bytes)
        }
    }

    /// 备份能不能开始：备份根目录在、不和卡 / 导入位置重叠、空间够，然后建备份文件夹。不行就返回原因（只停备份）。
    private static func prepareBackup(_ backup: Plan.Backup, for plan: Plan) -> String? {
        if let must = backup.mustExist, !isDirectory(must) {
            return "备份位置 \(displayPath(must)) 不见了，盘没插上？这次没备份"
        }
        if let must = backup.mustExist, let want = backup.mustExistVolume, volumeIdentity(of: must) != want {
            return "备份位置 \(displayPath(must)) 已经不在原来那块盘上了（盘拔掉了、共享断了？），这次没备份"
        }
        let probe = existingAncestor(of: backup.destination)
        if isWithin(probe, plan.source) || isWithin(plan.source, backup.destination) {
            return "备份位置和存储卡重叠了，没备份"
        }
        if isWithin(probe, plan.destination) || isWithin(plan.destination, backup.destination) {
            return "备份位置和导入位置是同一个地方，没备份"
        }
        if let free = freeBytes(near: backup.destination) {
            // 和导入位置在同一块盘上：主目标那份也要从这块盘里出。
            let alsoPrimary: Int64 = backup.sameVolume ? plan.totalBytes : 0
            let need = backup.totalBytes + alsoPrimary
            if free < need + spaceMargin {
                return "备份盘空间不够：要 \(BatchStore.sizeText(need))，只剩 \(BatchStore.sizeText(free))，没备份"
            }
        }
        do {
            if backup.mustExist == nil {
                try FileManager.default.createDirectory(at: backup.destination, withIntermediateDirectories: true)
            } else if !isDirectory(backup.destination) {
                try FileManager.default.createDirectory(at: backup.destination, withIntermediateDirectories: false)
            }
        } catch {
            return "建不了备份文件夹 \(displayPath(backup.destination))：\(describe(error))，没备份"
        }
        return nil
    }

    /// 「视频」这个名字上有东西、却不是真的文件夹（文件、替身）：说不通的原因。用 lstat：替身可能指到别处（甚至卡上），
    /// 跟着它走就写出目标文件夹了。
    private static func videoFolderProblem(_ folder: URL) -> String? {
        var st = stat()
        guard lstat(folder.path, &st) == 0, (st.st_mode & S_IFMT) != S_IFDIR else { return nil }
        return "目标里的「\(videoSubfolder)」不是文件夹（是个文件或替身），视频放不进去"
    }

    /// 建「视频」子文件夹（只建这一层，上一级一定已经在了）。已经有了就用它；不行就返回原因。
    private static func makeVideoFolder(_ folder: URL) -> String? {
        if let problem = videoFolderProblem(folder) { return problem }
        if isDirectory(folder) { return nil }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch {
            return "目标里建不了「\(videoSubfolder)」文件夹：\(describe(error))"
        }
        return videoFolderProblem(folder)
    }

    // MARK: 小工具

    /// 所有写操作的闸：只许是目标文件夹的直接子项（存储卡上的东西永远不碰）。
    /// 比的是目录本身（设备号 + inode），不比路径字符串 —— /tmp 和 /private/tmp、大小写、软链接都骗不过它。
    static func requireInside(_ url: URL, _ folder: URL) throws {
        let name = url.lastPathComponent
        var parent = stat(), root = stat()
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              stat(url.deletingLastPathComponent().path, &parent) == 0, stat(folder.path, &root) == 0,
              parent.st_dev == root.st_dev, parent.st_ino == root.st_ino else {
            throw ImportError.unsafePath(url.path)
        }
    }

    /// 这个名字上有没有东西（lstat：符号链接本身也算，悬空的也算）。
    static func entryExists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    /// a 在 b 里面（或就是 b）吗。两个都得存在。
    private static func isWithin(_ a: URL, _ b: URL) -> Bool {
        let pa = a.resolvingSymlinksInPath().path, pb = b.resolvingSymlinksInPath().path
        return pa == pb || pa.hasPrefix(pb.hasSuffix("/") ? pb : pb + "/")
    }

    /// 头尾各 64KB 的 SHA-256（不到 128KB 就整个文件），取前 16 字节。只当身份用（账本 key、先筛），
    /// 不当「两个文件一样」的证据。
    static func fingerprint(_ url: URL, size: Int64) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunk = 64 * 1024
        if size <= Int64(chunk * 2) {
            hasher.update(data: try handle.readToEnd() ?? Data())
        } else {
            hasher.update(data: try handle.read(upToCount: chunk) ?? Data())
            try handle.seek(toOffset: UInt64(size) - UInt64(chunk))
            hasher.update(data: try handle.read(upToCount: chunk) ?? Data())
        }
        return hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// 系统调用的 errno 包成错误，交给 describe 出中文原因。
    static func errnoError(_ code: Int32) -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    /// 测试用：LABELGUI_TEST_NO_RENAME_EXCL=1 假装目标卷不支持 RENAME_EXCL（走 copyOne 的 ENOTSUP 退路）。
    /// 只在设了 LABELGUI_DATA_DIR（隔离的测试数据目录）时生效，正常使用碰不到。
    static let pretendNoExclusiveRename: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["LABELGUI_TEST_NO_RENAME_EXCL"] == "1" && !(env["LABELGUI_DATA_DIR"] ?? "").isEmpty
    }()

    /// copyOne 走了 ENOTSUP 退路（lstat + 普通 rename）的次数：--ingest 打出来，回归核对退路真的走了 —— 只看导进来的
    /// 结果分不出走没走（审查发现：开关失效时 K1、K2 照样绿）。
    static let renameFallbacks = EventCounter()

    final class EventCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    /// 错误里的 POSIX 错误码（Foundation 包了一层的也挖出来）。
    static func posixCode(_ error: Error) -> Int32? {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return Int32(ns.code) }
        if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError, under.domain == NSPOSIXErrorDomain {
            return Int32(under.code)
        }
        guard ns.domain == NSCocoaErrorDomain else { return nil }
        switch ns.code {
        case NSFileReadNoPermissionError, NSFileWriteNoPermissionError: return EACCES
        case NSFileWriteOutOfSpaceError: return ENOSPC
        case NSFileReadNoSuchFileError, NSFileNoSuchFileError: return ENOENT
        default: return nil
        }
    }

    /// 给人看的原因：不用 Foundation 那句「你没有权限存储文件」之类读着不对路的话。
    static func describe(_ error: Error) -> String {
        switch posixCode(error) {
        case EACCES?, EPERM?: return "没有权限"
        case EIO?: return "I/O 错误"
        case ENOENT?: return "文件不见了"
        case ENOSPC?: return "盘满了"
        case ENXIO?, ENODEV?: return "设备断开了"
        case ENOTSUP?: return "这块盘 / 共享不支持这个操作"
        default: return (error as NSError).localizedDescription
        }
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func firstDotKey(_ name: String) -> String {
        String(name.lowercased().split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
    }

    /// 目标所在的盘还剩多少（目标还不存在就往上找存在的那一级）。
    /// 「重要用途可用」只有 APFS 算得准：exFAT / FAT / SMB 这些外接盘上常是 nil（会当成够）或 0（会永远不够），
    /// 那时退回普通的「可用」，再不行问 statfs。
    static func freeBytes(near url: URL) -> Int64? {
        let probe = existingAncestor(of: url)
        let v = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = v?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        if let plain = v?.volumeAvailableCapacity { return Int64(plain) }
        var fs = statfs()
        if statfs(probe.path, &fs) == 0 {
            let blocks = Int64(fs.f_bavail)
            let blockSize = Int64(fs.f_bsize)
            return blocks * blockSize
        }
        return v?.volumeAvailableCapacityForImportantUsage
    }

    /// 自己或往上第一个存在的那一级。
    private static func existingAncestor(of url: URL) -> URL {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        return probe
    }
}

extension CardImporter.Plan {
    /// 「312 张 · 624 个文件（RAW 312 · 其他 312）· 18.4 GB」—— 只说照片。
    var summaryLine: String {
        let files = copies.count
        let raw = rawCount
        let breakdown = raw == 0 || raw == files ? "" : "（RAW \(raw) · 其他 \(files - raw)）"
        let fileText = files == shotCount ? "" : " · \(files) 个文件\(breakdown)"
        return "\(shotCount) 张\(fileText) · \(BatchStore.sizeText(photoBytes))"
    }

    /// 按钮上的「312 张」「312 张 + 8 个视频」「8 个视频」。
    var countText: String {
        let clips = videos.copies.count
        if clips == 0 { return "\(shotCount) 张" }
        return shotCount == 0 ? "\(clips) 个视频" : "\(shotCount) 张 + \(clips) 个视频"
    }

    /// 视频放不下、光照片放得下（关掉「视频也导入」就能导）。
    var photosAloneFit: Bool {
        guard !copies.isEmpty, !videos.copies.isEmpty, !primaryEnoughSpace, let free = freeBytes else { return false }
        let copiesOnDisk: Int64 = backup?.sameVolume == true ? 2 : 1
        return free >= photoBytes * copiesOnDisk + CardImporter.spaceMargin
    }

    /// 「卡上还有 2 个视频导不了（如 CONTENTS/VIDEO/0001AB.MXF）」
    var outsideVideosText: String? {
        CardImporter.outsideVideosText(videos.outsideCount, videos.outsideExample)
    }

    /// 「卡上有 2 处读不出来：DCIM/101CANON、DCIM/102CANON」
    var scanProblemText: String? {
        guard !scanProblems.isEmpty else { return nil }
        let shown = scanProblems.prefix(3).joined(separator: "、") + (scanProblems.count > 3 ? " 等" : "")
        return "卡上有 \(scanProblems.count) 处读不出来：\(shown)"
    }

    /// 「3 张、1 个视频」（张数、视频个数，哪个是 0 就不提）。
    static func countsText(_ shots: Int, _ clips: Int) -> String {
        [shots > 0 ? "\(shots) 张" : nil, clips > 0 ? "\(clips) 个视频" : nil].compactMap { $0 }.joined(separator: "、")
    }

    /// 以前导过、现在电脑上找不到的。没有 = nil。
    var goneText: String? {
        guard importedGone + videos.importedGone > 0 else { return nil }
        return "\(Self.countsText(importedGone, videos.importedGone))以前导过、现在已经不在原来的位置了（挪走、改名、删了，或那块盘没插上）"
    }

    /// 上次备份没写成、备份里到现在还没有的。没有 = nil。
    var owedText: String? {
        guard backupOwed + videos.backupOwed > 0 else { return nil }
        return "\(Self.countsText(backupOwed, videos.backupOwed))上次备份没写成、备份里到现在还没有"
    }

    /// 「1 个文件是 0 字节（如 DCIM/100CANON/IMG_0002.CR3），多半没写完」
    var emptyFilesText: String? {
        guard let first = emptyFiles.first else { return nil }
        return "\(emptyFiles.count) 个文件是 0 字节（如 \(first)），多半没写完，用恢复软件也许还找得回来"
    }

    /// 「DCIM 以外还有 2 张照片没导（如 IMG_9001.CR3、MyShots/IMG_9002.JPG）」
    var strayPhotosText: String? {
        guard strayPhotoCount > 0 else { return nil }
        return "DCIM 以外还有 \(strayPhotoCount) 张照片没导（如 \(strayPhotoExamples.joined(separator: "、"))）"
    }

    /// 「3 个其他文件没导入（如 IMG_0008.WAV）」
    var otherFilesText: String? {
        guard otherCount > 0 else { return nil }
        return "\(otherCount) 个其他文件没导入（如 \(otherExamples.joined(separator: "、"))）"
    }
}

extension CardImporter {
    static func outsideVideosText(_ count: Int, _ example: String?) -> String? {
        guard count > 0 else { return nil }
        let shown = example.map { "（如 \($0)）" } ?? ""
        return "卡上还有 \(count) 个视频导不了\(shown)"
    }

    /// 「自己把「CONTENTS」「CINEMA」整个从卡上拷出来」
    static func copyWholeText(_ tops: [String]) -> String {
        let shown = tops.prefix(4).map { "「\($0)」" }.joined() + (tops.count > 4 ? " 等 \(tops.count) 处" : "")
        return "自己把\(shown)整个从卡上拷出来"
    }
}

extension CardImporter.Outcome {
    /// 「12 张」「12 张、3 个视频」「3 个视频」。
    var countText: String {
        if copiedVideos == 0 { return "\(copiedShots) 张" }
        return copiedShots == 0 ? "\(copiedVideos) 个视频" : "\(copiedShots) 张、\(copiedVideos) 个视频"
    }

    /// 没导进来的文件数：计划的减去导进来的（中途停下时后面没试的也算）。
    var missingFiles: Int { max(plannedFiles - copiedFiles, failed.count) }

    /// 该备份、没备份成的文件数（主目标那份没导进来的，备份里当然也没有）。
    var backupMissingFiles: Int { max(backupPlannedFiles - backupCopiedFiles, backupFailed.count) }
    /// 开了备份、备份没做全：「先别格式化」要两份都校验过才不说。
    var backupIncomplete: Bool {
        backupDestination != nil && (backupMissingFiles > 0 || backupAborted != nil || backupConflicts > 0)
    }

    /// 「备份没写全：3 个文件没备份到 T7 › 备份 › 20261104（备份盘满了）」
    var backupProblemText: String? {
        guard let dest = backupDestination, backupIncomplete else { return nil }
        let place = CardImporter.displayPath(dest)
        var lines: [String] = []
        if backupMissingFiles > 0 || backupAborted != nil {
            let why = backupAborted ?? backupFailed.first?.reason ?? "没写成"
            lines.append("备份没写全：\(backupMissingFiles) 个文件没备份到 \(place)（\(why)）")
        }
        if backupConflicts > 0 {
            lines.append("\(backupConflicts) 个（照片按张、视频按个）备份里同名的是别的文件，没法备份（在 \(place)）")
        }
        return lines.joined(separator: "；")
    }

    var summary: String {
        var text: String
        if cancelled {
            text = "已取消导入：导进来 \(countText)，存储卡上的照片没动，下次插卡会接着导剩下的"
            // 停在视频上：照片都在了，说清楚在哪（取消以后不自动打开）。
            if photosDone, copiedShots > 0, let destination {
                text += "（照片已经全部导完，在 \(CardImporter.displayPath(destination))）"
            }
        } else if let aborted {
            text = "导入中断：\(aborted)（已导进来 \(countText)）"
        } else {
            text = "导入完成：\(countText) · \(BatchStore.sizeText(copiedBytes)) · 用时 \(Self.durationText(elapsed))"
        }
        if !cancelled && missingFiles > 0 { text += " · \(missingFiles) 个文件没导进来" }
        if !scanProblems.isEmpty { text += " · 卡上有 \(scanProblems.count) 处读不出来" }
        if let renamedText { text += " · " + renamedText }
        if let renamedVideosText { text += " · " + renamedVideosText }
        if videosLeftOut > 0 { text += " · \(videosLeftOut) 个视频没导（「视频也导入」关着）" }
        if let outside = CardImporter.outsideVideosText(videosOutside, nil) { text += " · " + outside }
        if let dest = backupDestination, !cancelled {
            if backupIncomplete {
                text += " · 备份没做完" + (backupAborted.map { "（\($0)）" } ?? "（\(backupMissingFiles) 个文件没备份）")
            } else {
                text += " · 另备份 \(backupCopiedFiles) 个文件到 \(CardImporter.displayPath(dest))"
            }
        }
        return text
    }

    /// 「3 张和目标里别的照片重名，改名导入了（如 IMG_0001_2）」
    var renamedText: String? {
        guard renamedShots > 0 else { return nil }
        let example = renamedExample.map { "（如 \($0)）" } ?? ""
        return "\(renamedShots) 张和目标里别的照片重名，改名导入了\(example)"
    }

    /// 「2 个视频和「视频」里别的文件重名，改名导入了（如 C0001_2.MP4）」
    var renamedVideosText: String? {
        guard renamedVideos > 0 else { return nil }
        let example = renamedVideoExample.map { "（如 \($0)）" } ?? ""
        return "\(renamedVideos) 个视频和「\(CardImporter.videoSubfolder)」里别的文件重名，改名导入了\(example)"
    }

    /// 要用户记住的那句（BatchStore.importNotice）：有文件没导进来、卡上有读不出来的地方、中途停了。
    /// 用户自己点的取消不算（他知道）。
    func notice(card: String) -> String? {
        var parts: [String] = []
        if !cancelled && missingFiles > 0 {
            let names = failed.prefix(4).map(\.name).joined(separator: "、") + (failed.count > 4 ? " 等" : "")
            let why = failed.first.map { "：\(names)（\($0.reason)）" } ?? ""
            parts.append("\(missingFiles) 个文件没导进来\(why)")
        }
        if !scanProblems.isEmpty {
            let shown = scanProblems.prefix(2).joined(separator: "、") + (scanProblems.count > 2 ? " 等" : "")
            parts.append("卡上有 \(scanProblems.count) 处读不出来（\(shown)），那里的照片没导")
        }
        if let aborted { parts.append(aborted) }
        // 备份没做全：电脑上只有一份，同样先别格式化。补备份：再插卡勾「以前导入过的也再导一遍」、导进同一个文件夹 ——
        // 主目标里内容一样的不会重复复制，只从主目标那份补到备份。换了一天确认框默认是今天的新文件夹，照着勾重导会整张
        // 再导一份，所以写出原来那个文件夹和怎么选回它（审查发现）。
        let backupHint = !cancelled ? backupProblemText : nil
        if let backupHint { parts.append(backupHint) }
        // 改了名不是「先别格式化」的理由（照片都好好导进来了），只照实说一句。
        let info = [renamedText, renamedVideosText].compactMap { $0 }
        // 导不了的视频：再插一次也不会导，不能混进下面「再插一次会只补没导的」那句，单独说。取消了也要说。
        let outside = CardImporter.outsideVideosText(videosOutside, videosOutsideExample)
            .map { $0 + "，先别格式化，" + CardImporter.copyWholeText(videosOutsideTops) }
        if parts.isEmpty {
            var lines: [String] = info
            if let outside { lines.append(outside) }
            guard !lines.isEmpty else { return nil }
            return "存储卡「\(card)」：" + lines.joined(separator: "；")
        }
        var tail = " —— 先别格式化存储卡，再插一次会只补没导的"
        if backupHint != nil {
            let place = destination.map { "「\(CardImporter.displayPath($0))」" } ?? "原来那个文件夹"
            tail += "（补备份：再插这张卡、勾「以前导入过的也再导一遍」，导进同一个文件夹\(place) —— 换了一天就在" +
                "「更改 › 这次导进一个已有的文件夹…」里选它；已经导进去的不会重复复制，只补备份）"
        }
        let body: String = (parts + info).joined(separator: "；")
        var text: String = "存储卡「\(card)」：" + body + tail
        if let outside { text += "。另外" + outside }
        return text
    }

    static func durationText(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s < 60 { return "\(max(s, 0)) 秒" }
        if s < 3600 { return "\(s / 60) 分 \(s % 60) 秒" }
        return "\(s / 3600) 小时 \(s % 3600 / 60) 分"
    }
}

// MARK: - BatchStore：导完以后打开、提醒（导入本身在 CardImportJobs.swift）

extension BatchStore {
    /// 记下导完的一批。同一个文件夹（连着导了几张卡）就合起来：张数相加，有一张要分析就分析。
    /// 不同文件夹（比如跨了午夜）：横幅换成新的这批，旧的那批写进提醒，不能没人管。
    func recordFinishedImport(_ new: CardImporter.FinishedImport) {
        guard let earlier = finishedImport else {
            finishedImport = new
            return
        }
        if earlier.folder.standardizedFileURL.path == new.folder.standardizedFileURL.path {
            finishedImport = CardImporter.FinishedImport(folder: new.folder, analyze: earlier.analyze || new.analyze,
                                                         shots: earlier.shots + new.shots)
        } else {
            finishedImport = new
            addImportNotice("\(earlier.shots) 张导到了 \(CardImporter.displayPath(earlier.folder))，还没打开、没分析 —— " +
                            "用文件夹菜单「选择文件夹…」打开它")
        }
    }

    /// 一张卡导完（或没导成）的那一刻：排队的都导完了、没在跑别的、用户也没在挑片审片 → 打开导完的那批，
    /// 要分析就分析。还有卡排着队就先不开（开了也不能分析，分析的请求会丢 —— 审查发现）。用户在忙就
    /// 什么都不做，横幅留着等他点。
    func openFinishedImportIfReady(userBusy: Bool) {
        // 确认框里正开着选文件夹的面板（换导入位置）：也算在忙，横幅留着（BatchView 的 modalPanelOpen 管不到那个面板）。
        guard finishedImport != nil, queuedCardImports == 0, !isRunning, !userBusy,
              !CardImportCenter.pickingFolder else { return }
        openFinishedImport()
    }

    /// 横幅上的「打开并分析」/「打开」。
    func openFinishedImport() {
        guard let done = finishedImport, !isRunning else { return }
        finishedImport = nil
        // 导到外接盘上、还没打开盘就拔了：别打开一个空场次，说一声（照片在那块盘上，插回去用「选择文件夹…」打开）。
        if !CardImporter.directoryExists(done.folder) {
            addImportNotice("\(done.shots) 张导到了 \(CardImporter.displayPath(done.folder))，那里现在打不开（盘拔掉了？）—— " +
                            "插回去以后用文件夹菜单「选择文件夹…」打开")
            return
        }
        // 没切成（这一场还有改动没存上）：横幅留着等存上以后再点，别对着原来那一场跑分析。
        guard switchSession(to: done.folder) else {
            finishedImport = done
            return
        }
        // 按导到的这个位置认出的是已经改名 / 挪走的那一场（审查：「这次导进一个已有的文件夹…」选了原路径，或者确认之后
        // 那一场才挪走）：打开的是那一场，红条说了要改名再开。别接着分析 —— 分析的会是那一场（全部复用），红条被清掉，新导进来的
        // 照片照样没打开。导入横幅上留一句怎么打开新导的这批（不把 finishedImport 放回去：再点还是同一个死胡同）。
        if let away = lastSwitchOpenedElsewhere {
            addImportNotice("\(done.shots) 张导到了 \(CardImporter.displayPath(done.folder))，可按这个位置认出的是原来那一场" +
                            "（已改名 / 挪到 \(CardImporter.displayPath(away))），打开的是那一场、没分析，新导进来的这批还没打开 —— " +
                            "先在访达里给「\(done.folder.lastPathComponent)」改个名，再用文件夹菜单「选择文件夹…」打开它")
            return
        }
        if done.analyze { runAnalysis() }
    }

    /// 导入的提醒攒着（几张卡各有问题时都留着），最多 3 条，用户点掉才没。超了先扔最早的纯信息（改名导入了、
    /// 还没打开……），带「先别格式化」的问题提醒最后才扔 —— 不然后面几张卡各留一句「改名导入了」，就把前面那句
    /// 「备份没写全…先别格式化」挤掉了（审查发现）。
    func addImportNotice(_ text: String) {
        var lines = importNotice.map { $0.components(separatedBy: "\n") } ?? []
        lines.append(text)
        while lines.count > 3 {
            if let info = lines.firstIndex(where: { !$0.contains("先别格式化") }) {
                lines.remove(at: info)
            } else {
                lines.removeFirst()
            }
        }
        importNotice = lines.joined(separator: "\n")
    }
}

// MARK: - 无头测试

/// LABELGUI_DATA_DIR=<临时> LabelGUI --ingest <card_dir> --dest <dir> [--reimport] [--plan-only] [--cancel-after N]
///   [--cancel-at-bytes B] [--via-store [--no-analyze] [--preload-notice 文字]…] [--ledger-cap N] [--plant-after-plan 文件名]
///   [--plant-symlink-after-plan 文件名] [--plant-symlink-mid 文件名] [--rename-after-plan 路径]
///   [--pretend-volume-changed] [--pretend-backup-volume-changed]（假装确认之后导入位置 / 备份位置那块盘换了）
///   （--dest 也可以换成 --dest-root <根目录> / --into-existing <已有文件夹> / --use-saved-settings，
///    配 --save-settings 把 --dest-root 记进数据目录 —— 走界面那套「导到哪」，见 CardImportDestinations.swift）
///   [--backup <备份根目录>] [--backup-full-at N] [--unplug-backup-after N]（第二份备份；后两个是测试备份盘满、被拔）
///   [--no-videos]（「视频也导入」关着；不给就按设置，默认开）
///   [--serial]（一个文件校验、备份完才读下一个：取消点按字节数钉死的那几条要先后固定；平时两步交叠）
/// 账本在 LABELGUI_DATA_DIR 里；必须给 --dest —— 测试不往真的「图片」文件夹里写。
/// --cancel-after N：复制完 N 个文件就取消；--cancel-at-bytes B：复制到第 B 字节（文件中间）就取消
/// —— 验证 .part 清干净、账本只记了导完的。--plant-after-plan：计划做完、复制之前往目标里放一个同名文件
/// （模拟同一个文件夹刚导过另一张卡），验证整张跳过、不拆 RAW+JPG。这条路直接调 execute（不重做计划），
/// 测的就是 execute 自己的防线；--via-store 走界面那条（会重做计划）。
enum CardImportCLI {
    static func run(flagIndex: Int) -> Never {
        let args = CommandLine.arguments
        func option(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), args.count > i + 1 else { return nil }
            return args[i + 1]
        }
        CollageCLI.requireIsolatedDataDir("--ingest", "会写导入账本")
        if CardImporter.pretendNoExclusiveRename { print("（测试：假装目标卷不支持 RENAME_EXCL）") }
        // 导到哪：--dest 直接给目标文件夹（老用法）；或者走界面那套 —— --dest-root 导入根目录（按今天建 yyyyMMdd）、
        // --into-existing 导进已有的文件夹、--use-saved-settings 用数据目录里记住的根目录（--save-settings 先记下）。
        // 哪个都没给（或记住的是「图片」）就拒绝：测试不往真的「图片」里写。
        var settings = args.contains("--use-saved-settings") ? CardImporter.DestinationSettings.load(from: appDataDir)
            : CardImporter.DestinationSettings()
        if let root = option("--dest-root") {
            settings.root = CardImporter.savedFolder(for: URL(fileURLWithPath: root))
        }
        // --backup <根目录>：同时写第二份备份（在它里面建和导入位置同名的文件夹）。
        if let backupRoot = option("--backup") {
            settings.backup = CardImporter.savedFolder(for: URL(fileURLWithPath: backupRoot))
            settings.backupEnabled = true
        }
        if args.contains("--no-videos") { settings.importVideos = false }
        if args.contains("--save-settings") { settings.save(to: appDataDir) }
        let target: CardImporter.Target
        if let destPath = option("--dest") {
            target = CardImporter.Target(destination: URL(fileURLWithPath: destPath).standardizedFileURL,
                                         mustExist: nil, appending: false, issue: nil)
        } else if let existing = option("--into-existing") {
            target = CardImporter.target(settings: settings, choice: .existing(URL(fileURLWithPath: existing)))
        } else if settings.root != nil {
            target = CardImporter.target(settings: settings, choice: .saved)
        } else {
            print("--ingest 必须给 --dest <目标文件夹>（或 --dest-root / --into-existing；测试不往真的「图片」里写）")
            exit(2)
        }
        if let issue = target.issue {
            print("导入位置有问题：\(issue)")
            exit(3)
        }
        let backupTarget = CardImporter.backupTarget(settings: settings, primary: target)
        if let issue = backupTarget?.issue {
            print("备份位置有问题：\(issue)")
            exit(3)
        }
        let card = URL(fileURLWithPath: args[flagIndex + 1]).standardizedFileURL
        let dest = target.destination
        if let cap = option("--ledger-cap").flatMap(Int.init) { CardImporter.Ledger.cap = cap }
        let ledgerURL = appDataDir.appendingPathComponent(CardImporter.ledgerFileName)
        var plan: CardImporter.Plan
        do {
            plan = try CardImporter.plan(source: card, destination: dest, mustExist: target.mustExist,
                                         backup: backupTarget,
                                         ledger: CardImporter.Ledger.load(from: ledgerURL),
                                         includeImported: args.contains("--reimport"), includeVideos: settings.videosOn)
        } catch {
            print("读卡失败: \(CardImporter.describe(error))")
            exit(1)
        }
        print(describe(plan))
        for copy in plan.copies {
            print("  \(copy.source.pathComponents.suffix(3).joined(separator: "/")) → \(copy.target.lastPathComponent)")
        }
        for copy in plan.videos.copies {
            print("  \(copy.source.pathComponents.suffix(3).joined(separator: "/")) → " +
                  copy.target.pathComponents.suffix(2).joined(separator: "/"))
        }
        if args.contains("--plan-only") { exit(0) }

        if let planted = option("--plant-after-plan") {
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try? Data("planted by test".utf8).write(to: dest.appendingPathComponent(planted))
        }
        // 悬空的符号链接（fileExists 看不见它）：--plant-symlink-after-plan 计划做完就放（验证整张跳过）；
        // --plant-symlink-mid 第一个文件复制完才放（整张检查已经过了，只剩改名那道闸 —— 配
        // LABELGUI_TEST_NO_RENAME_EXCL=1 验证 RENAME_EXCL 的退路用 lstat 查、不会把它盖掉）。
        func plantSymlink(_ name: String) {
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try? FileManager.default.createSymbolicLink(atPath: dest.appendingPathComponent(name).path,
                                                        withDestinationPath: "nowhere-planted-by-test")
        }
        if let planted = option("--plant-symlink-after-plan") { plantSymlink(planted) }
        var midSymlink = option("--plant-symlink-mid")
        // --rename-after-plan 路径：计划做完、复制之前把它挪走（模拟确认之后外接盘被拔掉）—— 验证不导、
        // 也不在原来的路径上重新建出文件夹（那会落到系统盘上）。
        if let path = option("--rename-after-plan") {
            try? FileManager.default.moveItem(atPath: path, toPath: path + ".moved")
        }
        // --pretend-volume-changed / --pretend-backup-volume-changed：假装确认之后那块盘换了（排队时拔了、共享断了，原路径上
        // 留下系统盘上的空文件夹 —— 本机造不出来）：验证开始导之前再核对卷身份；配 --via-store 验证重做的计划带着确认时的那个。
        if args.contains("--pretend-volume-changed") { plan.mustExistVolume = "pretend-other-volume" }
        if args.contains("--pretend-backup-volume-changed") { plan.backup?.mustExistVolume = "pretend-other-volume" }
        // 备份盘的两种意外（测试用）：--backup-full-at N 第 N 次备份当成「盘满了」；--unplug-backup-after N
        // 主目标导完 N 个文件后把备份根目录挪走（像被拔掉）。主目标都要照常导完。
        let backupFullAt = option("--backup-full-at").flatMap(Int.init)
        var unplugBackupAfter = option("--unplug-backup-after").flatMap(Int.init)
        let backupRootPath = option("--backup")

        // --via-store：走界面同一条路 —— BatchStore.importFromCard（重做计划 → 复制）→ 像 BatchView 闲着时那样
        // 打开目标文件夹 → 自动开始分析，等全部跑完再打印。
        if args.contains("--via-store") {
            MainActor.assumeIsolated {
                let store = BatchStore(dataDir: appDataDir, pythonRoot: appConfig.resolvedPythonRoot(dataDir: appDataDir))
                let before = store.photoDir?.path ?? "-"
                // --preload-notice 文字（可以给几次）：开始前横幅上已经攒着的提醒（测 3 条上限先扔哪条）。
                for (i, arg) in args.enumerated() where arg == "--preload-notice" && i + 1 < args.count {
                    store.addImportNotice(args[i + 1])
                }
                // --eject：勾了「导完推出存储卡」。无头不碰真的盘，只打出「会推出哪张」。
                store.cardEjector = { print("推出：\($0.path)"); return nil }
                var openedEarly = false
                store.importFromCard(plan, analyzeAfter: !args.contains("--no-analyze"), ejectAfter: args.contains("--eject"))
                let deadline = Date().addingTimeInterval(900)
                // 像 BatchView 那样：每导完一张的那一刻看要不要打开。
                let watch = store.$importCompletions.dropFirst().sink { _ in
                    DispatchQueue.main.async { store.openFinishedImportIfReady(userBusy: false) }
                }
                while Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    if store.videoLane.isExporting, store.photoDir?.path != nil, store.photoDir?.path != before { openedEarly = true }
                    if !store.importing && !store.isRunning && store.finishedImport == nil && !store.videoLane.isExporting
                        && !store.cardsDone.contains(where: { $0.eject == .working }) { break }
                }
                withExtendedLifetime(watch) {}
                print("导入前打开的：\(before)")
                print("现在打开的：\(store.photoDir?.path ?? "-") · \(store.items.count) 张 · \(store.progressText)")
                if openedEarly { print("视频还在后台导的时候，照片已经打开了") }
                for done in store.cardsDone { print("导完：\(done.text) · 推出 \(done.eject)") }
                if let notice = store.importNotice { print("导入提醒：\(notice)") }
                if let error = store.lastError { print("lastError：\(error)") }
            }
            exit(0)
        }

        let flag = AnalysisEngine.CancelFlag()
        let cancelAfter = option("--cancel-after").flatMap(Int.init)
        let cancelAtBytes = option("--cancel-at-bytes").flatMap(Int64.init)
        let fault: ((Int) -> CardImporter.ImportError?)? = backupFullAt.map { at in
            { attempt in attempt == at ? CardImporter.ImportError.diskFull("备份测试") : nil }
        }
        let outcome = CardImporter.execute(plan, ledgerURL: ledgerURL, cancel: flag, progressInterval: 0,
                                           overlap: args.contains("--serial") ? 0 : 3,
                                           backupFault: fault) { files, bytes in
            if let n = cancelAfter, files >= n { flag.set() }
            if let b = cancelAtBytes, bytes >= b { flag.set() }
            if files >= 1, let name = midSymlink {
                midSymlink = nil
                plantSymlink(name)
            }
            if let n = unplugBackupAfter, files >= n, let root = backupRootPath {
                unplugBackupAfter = nil
                try? FileManager.default.moveItem(atPath: root, toPath: root + ".unplugged")
            }
        }
        print(outcome.summary + "（\(outcome.copiedFiles) 个文件）")
        print(String(format: "elapsed=%.3f", outcome.elapsed))
        print("RENAME_EXCL 退路：\(CardImporter.renameFallbacks.value) 次")
        if let probe = CardImporter.cacheProbe {
            print("校验之前还留在内存里：\(probe.resident)/\(probe.pages) 页（\(probe.files) 个文件）")
        }
        if let manifest = outcome.manifest { print("导入清单：\(manifest.path)") }
        for f in outcome.failed { print("  失败 \(f.name)：\(f.reason)") }
        if outcome.backupDestination != nil {
            print("备份：写成 \(outcome.backupCopiedFiles)/\(outcome.backupPlannedFiles) 个文件" +
                  (outcome.backupAborted.map { " · 停了：\($0)" } ?? ""))
            for f in outcome.backupFailed { print("  备份失败 \(f.name)：\(f.reason)") }
        }
        if let notice = outcome.notice(card: plan.sourceName) { print("导入提醒：\(notice)") }
        let clean = outcome.failed.isEmpty && outcome.aborted == nil && outcome.scanProblems.isEmpty
            && !outcome.backupIncomplete
        exit(clean ? 0 : 1)
    }

    static func describe(_ plan: CardImporter.Plan) -> String {
        var lines = ["卡「\(plan.sourceName)」：照片 \(plan.cardShots) 张 / \(plan.cardFiles) 个文件 · 视频 \(plan.videoCount)"]
        lines.append(plan.copies.isEmpty ? "要导入：没有" : "要导入：\(plan.summaryLine)")
        lines.append("跳过：以前导入过 \(plan.skippedImported) 张 · 目标里已有 \(plan.skippedInDest) 张 · 改名 \(plan.renamedShots) 张" +
                     (plan.previousFolders.isEmpty ? "" : " · 以前导到 \(plan.previousFolders.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: "、"))") +
                     (plan.previousFolderGone ? "（那个文件夹已经不在了）" : "") +
                     (plan.previousVolumeOffline.map { "（那块盘「\($0)」没插上）" } ?? ""))
        let videos = plan.videos
        if plan.videoCount > 0 {
            let what = videos.included ? "要导入 \(videos.copies.count) 个 · \(BatchStore.sizeText(videos.bytes))"
                : "不导入（关着），没导过的 \(videos.newCount) 个"
            var line: String = "视频：\(what) · 以前导入过 \(videos.skippedImported) 个"
            line += " · 已有 \(videos.skippedInDest) 个 · 改名 \(videos.renamed) 个"
            if let issue = videos.folderIssue { line += " · " + issue }
            lines.append(line)
        }
        if let outside = plan.outsideVideosText { lines.append("导不了的视频：\(outside)") }
        if plan.photosAloneFit { lines.append("光照片放得下，视频放不下") }
        if plan.pairedShots > 0 || plan.unconfirmedHalves > 0 {
            lines.append("RAW/JPG 配对：补成一对 \(plan.pairedShots) 张 · 认不准没配 \(plan.unconfirmedHalves) 张")
        }
        if plan.renamedShots > 0 {
            lines.append("改名：\(plan.renamedShots) 张（如 \(plan.renamedExample ?? "-")）· 其中 RAW+JPG 一起改 \(plan.renamedWithPair) 张")
        }
        if let elsewhere = plan.reimportElsewhere {
            lines.append("重导提醒：以前导到 \(elsewhere.path)，勾着重导会在这里再复制一份（不是补备份）")
        }
        if let other = plan.otherFilesText { lines.append("其他文件：\(other)") }
        for text in [plan.goneText, plan.owedText, plan.emptyFilesText, plan.strayPhotosText].compactMap({ $0 }) {
            lines.append("格式化前注意：\(text)")
        }
        if let problems = plan.scanProblemText { lines.append("读不出来：\(problems)") }
        lines.append("目标：\(CardImporter.displayPath(plan.destination))（原有 \(plan.existingInDest) 个文件）· 空间\(plan.enoughSpace ? "够" : "不够")")
        if let must = plan.mustExist { lines.append("必须已经在：\(must.path)") }
        if let backup = plan.backup {
            let space = plan.backupEnoughSpace ? "够" : "不够"
            let same = backup.sameVolume ? " · 和导入位置同一块盘" : ""
            let place = "备份：\(CardImporter.displayPath(backup.destination))（原有 \(backup.existingInBackup) 个文件）"
            let work = " · 要备份 \(backup.fileCount) 个文件（补备份 \(backup.fromPrimary.count) 个）"
            let rest = " · 备份里已有 \(backup.alreadyBackedUp) 个 · 没法备份 \(backup.conflicts) 张 · 空间\(space)\(same)"
            lines.append(place + work + rest)
        }
        return lines.joined(separator: "\n")
    }
}
