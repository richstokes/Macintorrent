// Objective-C facade over libtorrent. Swift only ever sees this header, so no C++
// types leak out. Every returned object is an immutable snapshot.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSErrorDomain const BTErrorDomain;
/// The error code when a torrent is already in the list. Everything else is 1.
static NSInteger const BTErrorDuplicate = 2;

typedef NS_ENUM(NSInteger, BTState) {
    BTStateCheckingResume,
    BTStateFetchingMetadata,
    BTStateChecking,
    BTStateDownloading,
    BTStateFinished,
    BTStateSeeding,
} NS_SWIFT_NAME(EngineState);

typedef NS_ENUM(NSInteger, BTTorrentFormat) {
    BTTorrentFormatHybrid,
    BTTorrentFormatV1 NS_SWIFT_NAME(v1),
    BTTorrentFormatV2 NS_SWIFT_NAME(v2),
} NS_SWIFT_NAME(TorrentFormat);

typedef NS_ENUM(NSInteger, BTEventKind) {
    BTEventKindMetadataReceived,
    BTEventKindFinished,
    BTEventKindStorageMoved,
    BTEventKindStorageMoveFailed,
    BTEventKindError,
    BTEventKindListenFailed,
    BTEventKindPortMapFailed,
    BTEventKindExternalAddress,
} NS_SWIFT_NAME(EngineEventKind);

NS_SWIFT_SENDABLE NS_SWIFT_NAME(EngineEvent)
@interface BTEvent : NSObject
@property (nonatomic, readonly) BTEventKind kind;
@property (nonatomic, readonly, copy, nullable) NSString *torrentID;
@property (nonatomic, readonly, copy) NSString *message;
@end

NS_SWIFT_SENDABLE NS_SWIFT_NAME(EngineStatus)
@interface BTTorrentStatus : NSObject
@property (nonatomic, readonly, copy) NSString *torrentID;
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly, copy) NSString *savePath;
@property (nonatomic, readonly, copy, nullable) NSString *infoHashV1;
@property (nonatomic, readonly, copy, nullable) NSString *infoHashV2;
@property (nonatomic, readonly, copy, nullable) NSString *errorMessage;
@property (nonatomic, readonly) BTState state;
@property (nonatomic, readonly) BOOL paused;
@property (nonatomic, readonly) BOOL autoManaged;
/// Downloading has stopped because the data can't be written, for example on a full disk.
/// errorMessage says why. The engine tries again every 10 minutes if autoManaged.
@property (nonatomic, readonly) BOOL writeFailed;
/// Being checked, and stops again afterwards.
@property (nonatomic, readonly) BOOL stopsAfterCheck;
@property (nonatomic, readonly) BOOL sequential;
@property (nonatomic, readonly) BOOL superSeeding;
@property (nonatomic, readonly) BOOL hasMetadata;
@property (nonatomic, readonly) BOOL movingStorage;
@property (nonatomic, readonly) double progress;
@property (nonatomic, readonly) int64_t totalSize;
@property (nonatomic, readonly) int64_t wantedSize;
@property (nonatomic, readonly) int64_t wantedDone;
@property (nonatomic, readonly) int64_t totalDone;
@property (nonatomic, readonly) int64_t downloaded;
@property (nonatomic, readonly) int64_t uploaded;
@property (nonatomic, readonly) int64_t wasted;
@property (nonatomic, readonly) int64_t downloadRate;
@property (nonatomic, readonly) int64_t uploadRate;
@property (nonatomic, readonly) NSInteger connectedSeeds;
@property (nonatomic, readonly) NSInteger connectedPeers;
@property (nonatomic, readonly) NSInteger swarmSeeds;
@property (nonatomic, readonly) NSInteger swarmPeers;
@property (nonatomic, readonly) NSInteger queuePosition;
@property (nonatomic, readonly) NSInteger downloadLimit;
@property (nonatomic, readonly) NSInteger uploadLimit;
@property (nonatomic, readonly) double availability;
/// Including connection attempts in progress.
@property (nonatomic, readonly) NSInteger connectionCount;
@property (nonatomic, readonly) NSInteger connectionLimit;
/// Known peers we could connect to but haven't.
@property (nonatomic, readonly) NSInteger connectCandidates;
@property (nonatomic, readonly) NSTimeInterval seedingDuration;
@property (nonatomic, readonly) NSTimeInterval activeDuration;
@property (nonatomic, readonly) NSDate *addedDate;
@property (nonatomic, readonly, nullable) NSDate *completedDate;
@end

NS_SWIFT_SENDABLE NS_SWIFT_NAME(EngineFile)
@interface BTFile : NSObject
@property (nonatomic, readonly) NSInteger index;
@property (nonatomic, readonly, copy) NSString *path;
@property (nonatomic, readonly) int64_t size;
@property (nonatomic, readonly) int64_t done;
/// libtorrent priority, 0 (skip) to 7 (top). 4 is the default.
@property (nonatomic, readonly) NSInteger priority;
@end

NS_SWIFT_SENDABLE NS_SWIFT_NAME(EnginePeer)
@interface BTPeer : NSObject
@property (nonatomic, readonly, copy) NSString *address;
@property (nonatomic, readonly, copy) NSString *client;
@property (nonatomic, readonly) double progress;
@property (nonatomic, readonly) int64_t downloadRate;
@property (nonatomic, readonly) int64_t uploadRate;
@property (nonatomic, readonly) int64_t downloaded;
@property (nonatomic, readonly) int64_t uploaded;
@property (nonatomic, readonly) BOOL encrypted;
@property (nonatomic, readonly) BOOL rc4;
@property (nonatomic, readonly) BOOL utp;
@property (nonatomic, readonly) BOOL webSeed;
@property (nonatomic, readonly) BOOL local;
/// It has pieces we want.
@property (nonatomic, readonly) BOOL interesting;
/// It isn't letting us download right now.
@property (nonatomic, readonly) BOOL chokingUs;
/// We are waiting for blocks we asked it for.
@property (nonatomic, readonly) BOOL hasRequests;
@property (nonatomic, readonly) BOOL incoming;
@property (nonatomic, readonly) BOOL holepunched;
@property (nonatomic, readonly) BOOL seed;
@property (nonatomic, readonly, copy) NSString *sources;
@end

NS_SWIFT_SENDABLE NS_SWIFT_NAME(EngineTracker)
@interface BTTracker : NSObject
@property (nonatomic, readonly, copy) NSString *url;
@property (nonatomic, readonly) NSInteger tier;
@property (nonatomic, readonly) BOOL verified;
@property (nonatomic, readonly) BOOL updating;
@property (nonatomic, readonly) NSInteger failures;
@property (nonatomic, readonly) NSInteger seeds;
@property (nonatomic, readonly) NSInteger peers;
@property (nonatomic, readonly, copy) NSString *message;
@property (nonatomic, readonly, nullable) NSDate *nextAnnounce;
@end

/// Static description of a torrent, parsed from a .torrent file or fetched metadata.
NS_SWIFT_SENDABLE NS_SWIFT_NAME(Metainfo)
@interface BTMetainfo : NSObject
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly, copy) NSString *comment;
@property (nonatomic, readonly, copy) NSString *creator;
@property (nonatomic, readonly, nullable) NSDate *creationDate;
@property (nonatomic, readonly) int64_t totalSize;
@property (nonatomic, readonly) NSInteger pieceLength;
@property (nonatomic, readonly) NSInteger pieceCount;
@property (nonatomic, readonly) BOOL isPrivate;
@property (nonatomic, readonly, copy, nullable) NSString *infoHashV1;
@property (nonatomic, readonly, copy, nullable) NSString *infoHashV2;
@property (nonatomic, readonly, copy) NSArray<BTFile *> *files;
/// Number of entries in the torrent including hidden pad files.
@property (nonatomic, readonly) NSInteger rawFileCount;
@property (nonatomic, readonly, copy) NSArray<NSString *> *trackers;

+ (nullable instancetype)metainfoWithData:(NSData *)data error:(NSError **)error;
/// Only the name, hashes and trackers are known for a magnet link.
+ (nullable instancetype)metainfoWithMagnet:(NSString *)magnet error:(NSError **)error;
@end

NS_SWIFT_SENDABLE NS_SWIFT_NAME(EngineSnapshot)
@interface BTSnapshot : NSObject
/// Torrents whose status changed since the previous poll.
@property (nonatomic, readonly, copy) NSArray<BTTorrentStatus *> *changed;
@property (nonatomic, readonly, copy) NSArray<BTEvent *> *events;
@property (nonatomic, readonly) NSInteger dhtNodes;
@property (nonatomic, readonly) NSInteger peerCount;
@property (nonatomic, readonly) int64_t sessionDownloaded;
@property (nonatomic, readonly) int64_t sessionUploaded;
@property (nonatomic, readonly) BOOL hasIncoming;
@property (nonatomic, readonly) NSInteger listenPort;
/// The port the router forwards to us, 0 if none.
@property (nonatomic, readonly) NSInteger mappedPort;
@end

/// A parsed IP blocklist. Accepts P2P, DAT and CIDR lines. Loopback, private and
/// link-local addresses are never blocked, so local peers keep working.
NS_SWIFT_SENDABLE NS_SWIFT_NAME(IPBlocklist)
@interface BTBlocklist : NSObject
@property (nonatomic, readonly) NSInteger ruleCount;
- (instancetype)init NS_UNAVAILABLE;
/// Takes a moment for a big list, so call it off the main thread.
- (instancetype)initWithData:(NSData *)data NS_DESIGNATED_INITIALIZER;
- (BOOL)blocksAddress:(NSString *)address;
@end

NS_SWIFT_NAME(EngineAddOptions)
@interface BTAddOptions : NSObject
@property (nonatomic, copy) NSString *savePath;
/// Indexed by raw file index. Empty means "everything at normal priority".
@property (nonatomic, copy) NSArray<NSNumber *> *filePriorities;
@property (nonatomic) BOOL paused;
@property (nonatomic) BOOL sequential;
@property (nonatomic) BOOL preallocate;
@property (nonatomic) BOOL skipHashCheck;
@property (nonatomic) BOOL enablePEX;
@property (nonatomic) NSInteger maxConnections;
@property (nonatomic) NSInteger maxUploads;
@end

NS_SWIFT_NAME(TorrentCreationOptions)
@interface BTCreateOptions : NSObject
@property (nonatomic, copy) NSString *sourcePath;
@property (nonatomic) BTTorrentFormat format;
/// 0 selects a size automatically.
@property (nonatomic) NSInteger pieceSize;
/// One array per tier.
@property (nonatomic, copy) NSArray<NSArray<NSString *> *> *trackerTiers;
@property (nonatomic, copy) NSArray<NSString *> *webSeeds;
@property (nonatomic, copy) NSString *comment;
@property (nonatomic) BOOL isPrivate;
@end

/// Not thread safe: call from one serial context (see TorrentEngine.swift).
@interface BTEngine : NSObject

@property (class, nonatomic, readonly) NSString *libraryVersion;
+ (BOOL)isKnownSetting:(NSString *)name;

- (instancetype)init NS_UNAVAILABLE;
/// `settings` uses libtorrent's own setting names. Unknown names are ignored.
- (instancetype)initWithDataDirectory:(NSURL *)directory
                             settings:(NSDictionary<NSString *, id> *)settings NS_DESIGNATED_INITIALIZER;

/// Restores every torrent from the previous run and returns how many were loaded.
- (NSInteger)restoreTorrentsWithMaxConnections:(NSInteger)maxConnections maxUploads:(NSInteger)maxUploads enablePEX:(BOOL)enablePEX;
- (BTSnapshot *)poll;
- (void)saveModifiedTorrents;
/// Saves everything and closes the session. The engine is unusable afterwards.
- (void)shutdown;

- (void)applySettings:(NSDictionary<NSString *, id> *)settings;
/// Drops every peer and connects again, so that a stricter policy covers existing connections.
- (void)reconnectPeers;
/// Looks at the network interfaces and routes again. Asks the router for the port again if wanted.
- (void)refreshNetworkAndMapPorts:(BOOL)mapPorts;
- (void)applyPerTorrentMaxConnections:(NSInteger)maxConnections maxUploads:(NSInteger)maxUploads enablePEX:(BOOL)enablePEX;
/// Replaces the IP blocklist and drops connected peers that it covers. nil blocks nothing.
- (void)setBlocklist:(nullable BTBlocklist *)blocklist;

- (nullable NSString *)addTorrentData:(NSData *)data options:(BTAddOptions *)options error:(NSError **)error;
- (nullable NSString *)addMagnet:(NSString *)magnet options:(BTAddOptions *)options error:(NSError **)error;
/// Joins the swarm to fetch metadata only. No payload is downloaded or saved.
- (nullable NSString *)beginMagnetPreview:(NSString *)magnet enablePEX:(BOOL)enablePEX error:(NSError **)error;
/// Whether a torrent or preview may exchange peers.
- (BOOL)isPEXEnabledForTorrent:(NSString *)torrentID;
- (nullable NSString *)commitPreview:(NSString *)previewID options:(BTAddOptions *)options error:(NSError **)error;
- (void)cancelPreview:(NSString *)previewID;

- (void)removeTorrent:(NSString *)torrentID;
- (void)pause:(NSString *)torrentID;
- (void)resume:(NSString *)torrentID;
- (void)forceStart:(NSString *)torrentID;
- (void)recheck:(NSString *)torrentID;
- (void)reannounce:(NSString *)torrentID;
- (void)setSequential:(BOOL)on torrent:(NSString *)torrentID;
- (void)setSuperSeeding:(BOOL)on torrent:(NSString *)torrentID;
- (void)setDownloadLimit:(NSInteger)down uploadLimit:(NSInteger)up torrent:(NSString *)torrentID;
- (void)setPriority:(NSInteger)priority files:(NSArray<NSNumber *> *)indexes torrent:(NSString *)torrentID;
/// Returns NO if the data is already there. Otherwise a storage moved or failed event follows.
- (BOOL)moveStorage:(NSString *)torrentID toPath:(NSString *)path;
/// -2 top, -1 up, 1 down, 2 bottom. Torrents moved together keep their order.
- (void)moveInQueue:(NSArray<NSString *> *)torrentIDs by:(NSInteger)direction;
- (void)addTracker:(NSString *)url torrent:(NSString *)torrentID;
- (void)removeTracker:(NSString *)url torrent:(NSString *)torrentID;
- (BOOL)addPeer:(NSString *)address port:(NSInteger)port torrent:(NSString *)torrentID;

/// Drops peers ("address:port") and refuses them until they are allowed again or the app quits.
- (void)ignorePeers:(NSArray<NSString *> *)addresses torrent:(NSString *)torrentID;
- (void)allowIgnoredPeersForTorrent:(NSString *)torrentID;
- (NSInteger)ignoredPeerCountForTorrent:(NSString *)torrentID;
/// How many ignored peers libtorrent probably still includes in connectCandidates.
- (NSInteger)ignoredCandidateCountForTorrent:(NSString *)torrentID;

- (nullable BTMetainfo *)metainfoForTorrent:(NSString *)torrentID;
- (NSArray<BTFile *> *)filesForTorrent:(NSString *)torrentID;
- (NSArray<BTPeer *> *)peersForTorrent:(NSString *)torrentID;
- (NSArray<BTTracker *> *)trackersForTorrent:(NSString *)torrentID;
/// One byte per piece: 0 missing, 1 downloading, 2 complete.
- (NSData *)pieceMapForTorrent:(NSString *)torrentID;
- (nullable NSString *)magnetLinkForTorrent:(NSString *)torrentID;
- (nullable NSData *)torrentFileForTorrent:(NSString *)torrentID error:(NSError **)error;

/// Hashes the source and returns the .torrent contents. Blocks, so call it off the
/// main thread. `progress` gets 0...1 on the calling thread; return NO to cancel.
+ (nullable NSData *)createTorrentWithOptions:(BTCreateOptions *)options
                                     progress:(BOOL (NS_NOESCAPE ^)(double))progress
                                        error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
