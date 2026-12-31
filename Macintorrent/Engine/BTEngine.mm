#import "BTEngine.h"

#include <algorithm>
#include <arpa/inet.h>
#include <cstdio>
#include <map>
#include <os/log.h>
#include <sys/resource.h>
#include <mutex>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/announce_entry.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/error_code.hpp>
#include <libtorrent/extensions.hpp>
#include <libtorrent/fingerprint.hpp>
#include <libtorrent/hex.hpp>
#include <libtorrent/ip_filter.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/peer_connection_handle.hpp>
#include <libtorrent/peer_info.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/session_params.hpp>
#include <libtorrent/session_stats.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/version.hpp>
#include <libtorrent/write_resume_data.hpp>

NSErrorDomain const BTErrorDomain = @"Macintorrent.Engine";

namespace {

NSString *str(std::string const &s) {
    NSString *out = [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSUTF8StringEncoding];
    // Names from the network are not guaranteed to be valid UTF-8.
    return out ?: [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSISOLatin1StringEncoding] ?: @"";
}

std::string cpp(NSString *s) { return s.UTF8String ?: ""; }

std::string path(NSString *s) { return s.length ? s.fileSystemRepresentation : ""; }

NSError *makeError(NSString *message, NSInteger code = 1) {
    return [NSError errorWithDomain:BTErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey : message}];
}

void setError(NSError **error, std::exception const &e) {
    if (error) *error = makeError(str(e.what()));
}

void setAddError(NSError **error, lt::system_error const &e) {
    if (!error) return;
    bool const duplicate = e.code() == lt::errors::duplicate_torrent;
    *error = duplicate ? makeError(@"This torrent is already in your list.", BTErrorDuplicate) : makeError(str(e.code().message()));
}

NSDate *date(std::time_t t) { return t > 0 ? [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)t] : nil; }

NSString *hashV1(lt::info_hash_t const &h) { return h.has_v1() ? str(lt::aux::to_hex(h.v1)) : nil; }
NSString *hashV2(lt::info_hash_t const &h) { return h.has_v2() ? str(lt::aux::to_hex(h.v2)) : nil; }

NSData *data(std::vector<char> const &v) { return [NSData dataWithBytes:v.data() length:v.size()]; }

lt::span<char const> span(NSData *d) { return {static_cast<char const *>(d.bytes), (long)d.length}; }

/// Sockets and open files share one limit, 2,560 when opened from Finder on macOS 27. libtorrent
/// caps its connections to fit that at launch, so high connection settings need more.
void raiseFileLimit() {
    constexpr rlim_t wanted = 16384;
    rlimit limit{};
    if (getrlimit(RLIMIT_NOFILE, &limit) != 0 || limit.rlim_cur >= wanted) return;
    rlim_t const before = limit.rlim_cur;
    limit.rlim_cur = std::min(wanted, limit.rlim_max);
    int const result = setrlimit(RLIMIT_NOFILE, &limit);
    os_log(OS_LOG_DEFAULT, "Macintorrent file limit %llu -> %llu, result %d", before, limit.rlim_cur, result);
}

std::string appVersion() {
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    return version.UTF8String ?: "0";
}

/// Addresses that can only be on our own network. Never blocked or dropped.
constexpr std::pair<char const *, char const *> localRanges[] = {
    {"10.0.0.0", "10.255.255.255"}, {"127.0.0.0", "127.255.255.255"}, {"169.254.0.0", "169.254.255.255"},
    {"172.16.0.0", "172.31.255.255"}, {"192.168.0.0", "192.168.255.255"}, {"::1", "::1"},
    {"fc00::", "fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"}, {"fe80::", "febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff"},
};

bool isLocal(lt::address const &address) {
    static auto const ranges = [] {
        std::vector<std::pair<lt::address, lt::address>> parsed;
        for (auto const &[first, last] : localRanges) parsed.emplace_back(lt::make_address(first), lt::make_address(last));
        return parsed;
    }();
    return std::any_of(ranges.begin(), ranges.end(), [&](auto const &r) {
        return address.is_v4() == r.first.is_v4() && !(address < r.first) && !(r.second < address);
    });
}

/// Peers one torrent refuses to talk to. libtorrent's own ban is written to the resume
/// data, and this has to be forgotten when the app quits.
class IgnoredPeers {
public:
    void add(lt::tcp::endpoint const &ep) {
        std::lock_guard lock(_mutex);
        _peers.insert_or_assign(ep.address(), Entry{ep.port()});
        _empty = false;
    }
    std::map<lt::address, std::uint16_t> clear() {
        std::lock_guard lock(_mutex);
        _empty = true;
        std::map<lt::address, std::uint16_t> ports;
        for (auto const &[address, entry] : std::exchange(_peers, {})) ports.emplace(address, entry.port);
        return ports;
    }
    void dropped(lt::address const &address, bool outgoing) {
        std::lock_guard lock(_mutex);
        if (auto it = _peers.find(address); it != _peers.end()) {
            it->second.drops++;
            it->second.outgoing = outgoing;
        }
    }
    /// libtorrent stops dialling a peer after max_failcount failures (3 by default), and never
    /// dials one that only ever connected to us.
    size_t candidates() const {
        std::lock_guard lock(_mutex);
        return std::count_if(_peers.begin(), _peers.end(), [](auto const &p) { return p.second.outgoing && p.second.drops < 3; });
    }
    bool contains(lt::address const &address) const {
        if (_empty) return false; // the usual case, checked for every peer every second
        std::lock_guard lock(_mutex);
        return _peers.contains(address);
    }
    size_t size() const {
        std::lock_guard lock(_mutex);
        return _peers.size();
    }

private:
    struct Entry {
        std::uint16_t port;
        int drops = 0;
        bool outgoing = true;
    };
    mutable std::mutex _mutex;
    std::map<lt::address, Entry> _peers;
    std::atomic<bool> _empty{true};
};

/// Runs on libtorrent's network thread.
struct IgnorePeerPlugin final : lt::peer_plugin {
    IgnorePeerPlugin(lt::peer_connection_handle c, std::shared_ptr<IgnoredPeers> ignored)
        : _connection(std::move(c)), _ignored(std::move(ignored)) {}
    lt::string_view type() const override { return "macintorrent_ignore"; }
    void on_connected() override { check(); }
    void tick() override { check(); }

private:
    void check() {
        if (_connection.is_disconnecting() || !_ignored->contains(_connection.remote().address())) return;
        _ignored->dropped(_connection.remote().address(), _connection.is_outgoing());
        // Counting it as a failure makes libtorrent back off and then stop trying this peer.
        _connection.disconnect(lt::errors::peer_banned, lt::operation_t::bittorrent, lt::peer_connection_interface::failure);
    }
    lt::peer_connection_handle _connection;
    std::shared_ptr<IgnoredPeers> _ignored;
};

struct IgnoreTorrentPlugin final : lt::torrent_plugin {
    explicit IgnoreTorrentPlugin(std::shared_ptr<IgnoredPeers> ignored) : _ignored(std::move(ignored)) {}
    std::shared_ptr<lt::peer_plugin> new_connection(lt::peer_connection_handle const &c) override {
        if (c.type() != lt::connection_type::bittorrent) return nullptr;
        return std::make_shared<IgnorePeerPlugin>(c, _ignored);
    }

private:
    std::shared_ptr<IgnoredPeers> _ignored;
};

/// Attaches the plugin while a torrent is being added and returns its list.
std::shared_ptr<IgnoredPeers> attachIgnoredPeers(lt::add_torrent_params &atp) {
    auto ignored = std::make_shared<IgnoredPeers>();
    atp.extensions.push_back([ignored](lt::torrent_handle const &, lt::client_data_t) {
        return std::make_shared<IgnoreTorrentPlugin>(ignored);
    });
    return ignored;
}

std::optional<lt::tcp::endpoint> parseEndpoint(std::string const &text) {
    auto const colon = text.rfind(':');
    if (colon == text.npos) return std::nullopt;
    std::string host = text.substr(0, colon);
    if (host.size() > 2 && host.front() == '[') host = host.substr(1, host.size() - 2);
    lt::error_code ec;
    auto const address = lt::make_address(host, ec);
    int const port = std::atoi(text.c_str() + colon + 1);
    if (ec || port < 1 || port > 65535) return std::nullopt;
    return lt::tcp::endpoint(address, static_cast<std::uint16_t>(port));
}

} // namespace

// MARK: - Value objects

@interface BTEvent ()
- (instancetype)initWithKind:(BTEventKind)kind torrent:(nullable NSString *)torrentID message:(NSString *)message;
@end
@implementation BTEvent
- (instancetype)initWithKind:(BTEventKind)kind torrent:(NSString *)torrentID message:(NSString *)message {
    if ((self = [super init])) {
        _kind = kind;
        _torrentID = [torrentID copy];
        _message = [message copy];
    }
    return self;
}
@end

@interface BTTorrentStatus ()
- (instancetype)initWithStatus:(lt::torrent_status const &)st torrentID:(NSString *)torrentID writeError:(NSString *)writeError;
@end
@implementation BTTorrentStatus
- (instancetype)initWithStatus:(lt::torrent_status const &)st torrentID:(NSString *)torrentID writeError:(NSString *)writeError {
    if (!(self = [super init])) return nil;
    _torrentID = [torrentID copy];
    _name = str(st.name);
    _savePath = str(st.save_path);
    _infoHashV1 = hashV1(st.info_hashes);
    _infoHashV2 = hashV2(st.info_hashes);
    if (st.errc) {
        std::string message = st.errc.message();
        if (st.error_file >= lt::file_index_t{0}) {
            if (auto ti = st.torrent_file.lock(); ti && st.error_file < ti->layout().end_file()) {
                message += " (" + std::string(ti->layout().file_name(st.error_file)) + ")";
            }
        }
        _errorMessage = str(message);
    } else if ((st.flags & lt::torrent_flags::upload_mode) && !(st.flags & lt::torrent_flags::paused) && !st.is_finished) {
        // libtorrent doesn't count this as an error. It just stops downloading.
        _writeFailed = YES;
        _errorMessage = [NSString stringWithFormat:@"Can’t save the download: %@", writeError ?: @"writing failed"];
    }
    switch (st.state) {
        case lt::torrent_status::checking_files: _state = BTStateChecking; break;
        case lt::torrent_status::downloading_metadata: _state = BTStateFetchingMetadata; break;
        case lt::torrent_status::downloading: _state = BTStateDownloading; break;
        case lt::torrent_status::finished: _state = BTStateFinished; break;
        case lt::torrent_status::seeding: _state = BTStateSeeding; break;
        default: _state = BTStateCheckingResume; break;
    }
    _paused = bool(st.flags & lt::torrent_flags::paused);
    _autoManaged = bool(st.flags & lt::torrent_flags::auto_managed);
    _stopsAfterCheck = bool(st.flags & lt::torrent_flags::stop_when_ready);
    _sequential = bool(st.flags & lt::torrent_flags::sequential_download);
    _superSeeding = bool(st.flags & lt::torrent_flags::super_seeding);
    _hasMetadata = st.has_metadata;
    _movingStorage = st.moving_storage;
    _progress = st.progress_ppm / 1'000'000.0;
    _totalSize = st.total;
    _wantedSize = st.total_wanted;
    _wantedDone = st.total_wanted_done;
    _totalDone = st.total_done;
    _downloaded = st.all_time_download;
    _uploaded = st.all_time_upload;
    _wasted = st.total_failed_bytes + st.total_redundant_bytes;
    _downloadRate = st.download_payload_rate;
    _uploadRate = st.upload_payload_rate;
    _connectedSeeds = st.num_seeds;
    _connectedPeers = std::max(0, st.num_peers - st.num_seeds);
    _swarmSeeds = std::max(st.num_complete, st.list_seeds);
    _swarmPeers = std::max(st.num_incomplete, st.list_peers - st.list_seeds);
    _queuePosition = static_cast<int>(st.queue_position);
    _downloadLimit = std::max(0, st.download_limit);
    _uploadLimit = std::max(0, st.upload_limit);
    _connectionCount = st.num_connections;
    _connectionLimit = st.connections_limit;
    _connectCandidates = st.connect_candidates;
    _availability = std::max(0.f, st.distributed_copies);
    _seedingDuration = (NSTimeInterval)st.seeding_duration.count();
    _activeDuration = (NSTimeInterval)st.active_duration.count();
    _addedDate = date(st.added_time) ?: [NSDate date];
    _completedDate = date(st.completed_time);
    return self;
}
@end

@interface BTFile ()
- (instancetype)initWithIndex:(NSInteger)index path:(NSString *)path size:(int64_t)size done:(int64_t)done priority:(NSInteger)priority;
@end
@implementation BTFile
- (instancetype)initWithIndex:(NSInteger)index path:(NSString *)path size:(int64_t)size done:(int64_t)done priority:(NSInteger)priority {
    if ((self = [super init])) {
        _index = index;
        _path = [path copy];
        _size = size;
        _done = done;
        _priority = priority;
    }
    return self;
}
@end

@interface BTPeer ()
- (instancetype)initWithPeer:(lt::peer_info const &)p;
@end
@implementation BTPeer
- (instancetype)initWithPeer:(lt::peer_info const &)p {
    if (!(self = [super init])) return nil;
    using pi = lt::peer_info;
    if (p.flags & pi::i2p_socket) {
        _address = @"I2P";
    } else {
        auto ep = p.remote_endpoint();
        std::string addr = ep.address().to_string();
        if (ep.address().is_v6()) addr = "[" + addr + "]";
        _address = str(addr + ":" + std::to_string(ep.port()));
        _local = isLocal(ep.address());
    }
    _client = str(p.client);
    _progress = p.progress_ppm / 1'000'000.0;
    _downloadRate = p.payload_down_speed;
    _uploadRate = p.payload_up_speed;
    _downloaded = p.total_download;
    _uploaded = p.total_upload;
    _rc4 = bool(p.flags & pi::rc4_encrypted);
    _encrypted = _rc4 || bool(p.flags & pi::plaintext_encrypted) || bool(p.flags & pi::ssl_socket);
    _utp = bool(p.flags & pi::utp_socket);
    _webSeed = bool(p.connection_type & (pi::web_seed | pi::http_seed));
    _interesting = bool(p.flags & pi::interesting);
    _chokingUs = bool(p.flags & pi::remote_choked);
    _hasRequests = p.download_queue_length > 0;
    _incoming = !(p.flags & pi::outgoing_connection);
    _holepunched = bool(p.flags & pi::holepunched);
    _seed = bool(p.flags & pi::seed);
    NSMutableArray<NSString *> *sources = [NSMutableArray array];
    if (p.source & pi::tracker) [sources addObject:@"Tracker"];
    if (p.source & pi::dht) [sources addObject:@"DHT"];
    if (p.source & pi::pex) [sources addObject:@"PEX"];
    if (p.source & pi::lsd) [sources addObject:@"Local"];
    if (p.source & pi::incoming) [sources addObject:@"Incoming"];
    if (p.source & pi::resume_data) [sources addObject:@"Saved"];
    _sources = [sources componentsJoinedByString:@", "];
    return self;
}
@end

@interface BTTracker ()
- (instancetype)initWithEntry:(lt::announce_entry const &)e;
@end
@implementation BTTracker
- (instancetype)initWithEntry:(lt::announce_entry const &)e {
    if (!(self = [super init])) return nil;
    _url = str(e.url);
    _tier = e.tier;
    _verified = e.verified;
    int seeds = -1, peers = -1, fails = -1;
    std::string message;
    std::optional<lt::time_point32> next;
    // A tracker is announced to once per listen interface and hash version. Any one
    // of them working means the tracker works.
    for (auto const &ep : e.endpoints) {
        if (!ep.enabled) continue;
        for (auto const &ih : ep.info_hashes) {
            if (ih.updating) _updating = YES;
            if (ih.next_announce == (lt::time_point32::min)()) continue;
            seeds = std::max(seeds, ih.scrape_complete);
            peers = std::max(peers, ih.scrape_incomplete);
            if (fails < 0 || ih.fails < fails) {
                fails = ih.fails;
                message = !ih.message.empty() ? ih.message : ih.last_error ? ih.last_error.message() : "";
                next = ih.next_announce;
            }
        }
    }
    _seeds = seeds;
    _peers = peers;
    _failures = std::max(0, fails);
    _message = str(message);
    if (next) {
        auto secs = lt::total_seconds(*next - lt::time_point_cast<lt::seconds32>(lt::clock_type::now()));
        if (secs > 0) _nextAnnounce = [NSDate dateWithTimeIntervalSinceNow:(NSTimeInterval)secs];
    }
    return self;
}
@end

@interface BTMetainfo ()
- (instancetype)initWithParams:(lt::add_torrent_params const &)atp;
@end
@implementation BTMetainfo
- (instancetype)initWithParams:(lt::add_torrent_params const &)atp {
    if (!(self = [super init])) return nil;
    _name = str(atp.name);
    _comment = str(atp.comment);
    _creator = str(atp.created_by);
    _creationDate = date(atp.creation_date);
    auto hashes = atp.ti ? atp.ti->info_hashes() : atp.info_hashes;
    _infoHashV1 = hashV1(hashes);
    _infoHashV2 = hashV2(hashes);
    NSMutableArray<NSString *> *trackers = [NSMutableArray array];
    for (auto const &t : atp.trackers) [trackers addObject:str(t)];
    _trackers = trackers;
    NSMutableArray<BTFile *> *files = [NSMutableArray array];
    if (atp.ti) {
        auto const &layout = atp.ti->layout();
        _name = str(atp.ti->name());
        _pieceLength = layout.piece_length();
        _pieceCount = layout.num_pieces();
        _isPrivate = atp.ti->priv();
        _rawFileCount = layout.num_files();
        for (auto i : layout.file_range()) {
            if (layout.pad_file_at(i)) continue;
            auto const priority = static_cast<int>(i) < (int)atp.file_priorities.size()
                ? static_cast<int>(static_cast<std::uint8_t>(atp.file_priorities[static_cast<size_t>(static_cast<int>(i))])) : 4;
            _totalSize += layout.file_size(i);
            [files addObject:[[BTFile alloc] initWithIndex:static_cast<int>(i)
                                                      path:str(layout.file_path(i))
                                                      size:layout.file_size(i)
                                                      done:0
                                                  priority:priority]];
        }
    }
    _files = files;
    return self;
}
+ (instancetype)metainfoWithData:(NSData *)d error:(NSError **)error {
    try {
        return [[BTMetainfo alloc] initWithParams:lt::load_torrent_buffer(span(d))];
    } catch (std::exception const &e) {
        setError(error, e);
        return nil;
    }
}
+ (instancetype)metainfoWithMagnet:(NSString *)magnet error:(NSError **)error {
    try {
        return [[BTMetainfo alloc] initWithParams:lt::parse_magnet_uri(cpp(magnet))];
    } catch (std::exception const &e) {
        setError(error, e);
        return nil;
    }
}
@end

@interface BTSnapshot ()
@property (nonatomic, readwrite, copy) NSArray<BTTorrentStatus *> *changed;
@property (nonatomic, readwrite, copy) NSArray<BTEvent *> *events;
@property (nonatomic, readwrite) NSInteger dhtNodes;
@property (nonatomic, readwrite) NSInteger peerCount;
@property (nonatomic, readwrite) int64_t sessionDownloaded;
@property (nonatomic, readwrite) int64_t sessionUploaded;
@property (nonatomic, readwrite) BOOL hasIncoming;
@property (nonatomic, readwrite) NSInteger listenPort;
@property (nonatomic, readwrite) NSInteger mappedPort;
@end
@implementation BTSnapshot
@end

@implementation BTAddOptions
- (instancetype)init {
    if ((self = [super init])) {
        _savePath = NSTemporaryDirectory();
        _filePriorities = @[];
        _enablePEX = YES;
        _maxConnections = -1;
        _maxUploads = -1;
    }
    return self;
}
@end

@implementation BTCreateOptions
- (instancetype)init {
    if ((self = [super init])) {
        _sourcePath = @"";
        _trackerTiers = @[];
        _webSeeds = @[];
        _comment = @"";
    }
    return self;
}
@end

// MARK: - Blocklist

/// Lists run to hundreds of thousands of lines, so this avoids sscanf and allocations.
/// DAT lists zero-pad octets (001.002.003.004), which inet_pton rejects.
static std::optional<lt::address_v4> parseV4(std::string_view s) {
    std::uint32_t result = 0;
    size_t i = 0;
    for (int octet = 0; octet < 4; ++octet) {
        if (octet > 0 && (i >= s.size() || s[i++] != '.')) return std::nullopt;
        size_t const start = i;
        unsigned value = 0;
        while (i < s.size() && i - start < 3 && s[i] >= '0' && s[i] <= '9') value = value * 10 + unsigned(s[i++] - '0');
        if (i == start || value > 255) return std::nullopt;
        result = result << 8 | value;
    }
    if (i != s.size()) return std::nullopt;
    return lt::address_v4(result);
}

static std::string_view trim(std::string_view s) {
    while (!s.empty() && isspace((unsigned char)s.front())) s.remove_prefix(1);
    while (!s.empty() && isspace((unsigned char)s.back())) s.remove_suffix(1);
    return s;
}

static bool addRange(lt::ip_filter &filter, std::string_view range) {
    range = trim(range);
    if (auto slash = range.find('/'); slash != range.npos) {
        std::string const bitsText(range.substr(slash + 1));
        char *end = nullptr;
        long const bits = std::strtol(bitsText.c_str(), &end, 10);
        if (bitsText.empty() || *end) return false;
        auto const host = range.substr(0, slash);
        if (auto v4 = parseV4(host)) {
            if (bits < 0 || bits > 32) return false;
            uint32_t const mask = bits == 0 ? 0 : ~uint32_t(0) << (32 - bits);
            uint32_t const base = v4->to_uint() & mask;
            filter.add_rule(lt::address_v4(base), lt::address_v4(base | ~mask), lt::ip_filter::blocked);
            return true;
        }
        lt::error_code ec;
        auto const v6 = lt::make_address_v6(std::string(host), ec);
        if (ec || bits < 0 || bits > 128) return false;
        auto first = v6.to_bytes(), last = first;
        for (int bit = (int)bits; bit < 128; ++bit) {
            first[bit / 8] &= ~(0x80 >> (bit % 8));
            last[bit / 8] |= 0x80 >> (bit % 8);
        }
        filter.add_rule(lt::address_v6(first), lt::address_v6(last), lt::ip_filter::blocked);
        return true;
    }
    auto const dash = range.find('-');
    auto const from = trim(range.substr(0, dash));
    auto const to = dash == range.npos ? from : trim(range.substr(dash + 1));
    if (auto const first = parseV4(from)) {
        auto const last = parseV4(to);
        if (!last || *last < *first) return false;
        filter.add_rule(*first, *last, lt::ip_filter::blocked);
        return true;
    }
    // Anything without two colons can't be IPv6.
    if (std::count(from.begin(), from.end(), ':') < 2) return false;
    lt::error_code ec;
    auto const first = lt::make_address_v6(std::string(from), ec);
    if (ec) return false;
    auto const last = lt::make_address_v6(std::string(to), ec);
    if (ec || last < first) return false;
    filter.add_rule(first, last, lt::ip_filter::blocked);
    return true;
}

/// DAT lines are "range , level , name". From level 127 up they are there to be let through.
static bool isAllowedByLevel(std::string_view afterRange) {
    auto const comma = afterRange.find(',');
    if (comma == afterRange.npos) return false;
    auto const level = trim(afterRange.substr(0, comma));
    if (level.empty() || level.size() > 4 || !std::all_of(level.begin(), level.end(), [](unsigned char c) { return isdigit(c); })) return false;
    return std::stoi(std::string(level)) >= 127;
}

static bool addLine(lt::ip_filter &filter, std::string_view line) {
    // P2P ("name:range") is by far the most common. The name can contain colons.
    if (auto colon = line.rfind(':'); colon != line.npos && addRange(filter, line.substr(colon + 1))) return true;
    // CIDR and bare ranges, then DAT ("range , level , name").
    if (addRange(filter, line)) return true;
    if (auto comma = line.find(','); comma != line.npos) {
        if (isAllowedByLevel(line.substr(comma + 1))) {
            lt::ip_filter unused;
            if (addRange(unused, line.substr(0, comma))) return false;
        }
        if (addRange(filter, line.substr(0, comma))) return true;
    }
    // P2P with IPv6, where the colons after the name belong to the address.
    if (auto colon = line.find(':'); colon != line.npos && addRange(filter, line.substr(colon + 1))) return true;
    return false;
}

@interface BTBlocklist ()
- (lt::ip_filter)filter;
@end
@implementation BTBlocklist {
    lt::ip_filter _filter;
}
- (instancetype)initWithData:(NSData *)d {
    if (!(self = [super init])) return nil;
    std::string_view rest(static_cast<char const *>(d.bytes), d.length);
    while (!rest.empty()) {
        auto const eol = rest.find('\n');
        auto const line = trim(rest.substr(0, eol));
        rest = eol == rest.npos ? std::string_view{} : rest.substr(eol + 1);
        if (line.empty() || line.front() == '#' || line.front() == ';') continue;
        if (addLine(_filter, line)) ++_ruleCount;
    }
    for (auto const &[first, last] : localRanges) _filter.add_rule(lt::make_address(first), lt::make_address(last), 0);
    return self;
}
- (lt::ip_filter)filter {
    return _filter;
}
- (BOOL)blocksAddress:(NSString *)address {
    lt::error_code ec;
    auto const parsed = lt::make_address(cpp(address), ec);
    return !ec && (_filter.access(parsed) & lt::ip_filter::blocked);
}
@end

// MARK: - Engine

@implementation BTEngine {
    std::unique_ptr<lt::session> _session;
    std::map<std::string, lt::torrent_handle> _handles;
    std::unordered_map<lt::torrent_handle, std::string> _ids;
    std::map<std::string, std::shared_ptr<IgnoredPeers>> _ignored;
    // Magnet previews are in the session but hidden from everything else.
    std::map<std::string, lt::torrent_handle> _previews;
    NSURL *_resumeDirectory;
    NSURL *_sessionFile;
    NSURL *_orderFile;
    int _outstandingSaves;
    // Last known session counters, so a poll always has a complete answer.
    NSInteger _dhtNodes, _peerCount;
    int64_t _downloaded, _uploaded;
    BOOL _hasIncoming;
    // External ports by mapping. A router can answer over both UPnP and NAT-PMP.
    std::map<std::string, int> _mappings;
    std::string _listenInterfaces;
    // The last file error by torrent.
    NSMutableDictionary<NSString *, NSString *> *_writeErrors;
}

+ (NSString *)libraryVersion {
    return str(lt::version());
}

+ (BOOL)isKnownSetting:(NSString *)name {
    return lt::setting_by_name(cpp(name)) >= 0;
}

static void fill(lt::settings_pack &pack, NSDictionary<NSString *, id> *settings) {
    [settings enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *) {
        int const index = lt::setting_by_name(cpp(key));
        if (index < 0) {
            NSLog(@"Macintorrent: unknown engine setting %@", key);
            return;
        }
        switch (index & lt::settings_pack::type_mask) {
            case lt::settings_pack::string_type_base: pack.set_str(index, cpp(value)); break;
            case lt::settings_pack::int_type_base: pack.set_int(index, [value intValue]); break;
            case lt::settings_pack::bool_type_base: pack.set_bool(index, [value boolValue]); break;
        }
    }];
}

- (instancetype)initWithDataDirectory:(NSURL *)directory settings:(NSDictionary<NSString *, id> *)settings {
    raiseFileLimit();
    if (!(self = [super init])) return nil;
    _writeErrors = [NSMutableDictionary dictionary];
    _resumeDirectory = [directory URLByAppendingPathComponent:@"Resume" isDirectory:YES];
    _sessionFile = [directory URLByAppendingPathComponent:@"session.state"];
    _orderFile = [directory URLByAppendingPathComponent:@"queue.plist"];
    [NSFileManager.defaultManager createDirectoryAtURL:_resumeDirectory withIntermediateDirectories:YES attributes:nil error:nil];

    lt::session_params params;
    if (NSData *saved = [NSData dataWithContentsOfURL:_sessionFile]) {
        // Only the DHT routing table is worth keeping. Settings always come from the app.
        try {
            params = lt::read_session_params(span(saved), lt::session_handle::save_dht_state);
        } catch (std::exception const &e) {
            NSLog(@"Macintorrent: ignoring unreadable session state: %s", e.what());
        }
    }
    auto &pack = params.settings;
    pack.set_str(lt::settings_pack::user_agent, "Macintorrent/" + appVersion() + " libtorrent/" LIBTORRENT_VERSION);
    int major = 0, minor = 0, patch = 0;
    std::sscanf(appVersion().c_str(), "%d.%d.%d", &major, &minor, &patch);
    pack.set_str(lt::settings_pack::peer_fingerprint, lt::generate_fingerprint("MI", major, minor, patch, 0));
    pack.set_int(lt::settings_pack::alert_queue_size, 50'000);
    pack.set_int(lt::settings_pack::stop_tracker_timeout, 2);
    pack.set_int(lt::settings_pack::alert_mask,
                 lt::alert_category::error | lt::alert_category::status | lt::alert_category::storage | lt::alert_category::port_mapping);
    fill(pack, settings);
    _listenInterfaces = pack.get_str(lt::settings_pack::listen_interfaces);
    _session = std::make_unique<lt::session>(std::move(params));
    return self;
}

- (void)dealloc {
    // The normal path is -shutdown. This only matters for tests and early exits.
    _session.reset();
}

// MARK: Lookup

- (std::optional<lt::torrent_handle>)handle:(NSString *)torrentID {
    auto it = _handles.find(cpp(torrentID));
    if (it != _handles.end() && it->second.is_valid()) return it->second;
    it = _previews.find(cpp(torrentID));
    if (it != _previews.end() && it->second.is_valid()) return it->second;
    return std::nullopt;
}

- (NSString *)idFor:(lt::torrent_handle const &)h {
    auto it = _ids.find(h);
    return it == _ids.end() ? nil : str(it->second);
}

- (NSURL *)resumeFile:(NSString *)torrentID {
    return [_resumeDirectory URLByAppendingPathComponent:[torrentID stringByAppendingPathExtension:@"resume"]];
}

/// Runs an operation on a handle. A torrent can vanish at any moment, so failure is not exceptional.
- (void)with:(NSString *)torrentID do:(void (^)(lt::torrent_handle &))block {
    auto h = [self handle:torrentID];
    if (!h) return;
    try {
        block(*h);
    } catch (std::exception const &e) {
        NSLog(@"Macintorrent: engine call failed: %s", e.what());
    }
}

// MARK: Lifecycle

- (NSInteger)restoreTorrentsWithMaxConnections:(NSInteger)maxConnections maxUploads:(NSInteger)maxUploads enablePEX:(BOOL)enablePEX {
    NSArray<NSURL *> *found = [NSFileManager.defaultManager contentsOfDirectoryAtURL:_resumeDirectory includingPropertiesForKeys:nil options:0 error:nil] ?: @[];
    NSArray<NSString *> *order = [NSArray arrayWithContentsOfURL:_orderFile error:nil] ?: @[];
    // Queue position follows insertion order, so load in the saved order.
    NSArray<NSURL *> *files = [found sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSUInteger ia = [order indexOfObject:a.lastPathComponent.stringByDeletingPathExtension];
        NSUInteger ib = [order indexOfObject:b.lastPathComponent.stringByDeletingPathExtension];
        return ia < ib ? NSOrderedAscending : ia > ib ? NSOrderedDescending : NSOrderedSame;
    }];
    NSInteger count = 0;
    for (NSURL *file in files) {
        if (![file.pathExtension isEqualToString:@"resume"]) continue;
        NSData *d = [NSData dataWithContentsOfURL:file];
        if (!d) continue;
        try {
            auto atp = lt::read_resume_data(span(d));
            atp.max_connections = (int)maxConnections;
            atp.max_uploads = (int)maxUploads;
            atp.flags &= ~lt::torrent_flags::upload_mode; // the disk may have room again
            if (enablePEX) atp.flags &= ~lt::torrent_flags::disable_pex;
            else atp.flags |= lt::torrent_flags::disable_pex;
            auto ignored = attachIgnoredPeers(atp);
            auto h = _session->add_torrent(std::move(atp));
            std::string const key = cpp(file.lastPathComponent.stringByDeletingPathExtension);
            _ignored[key] = ignored;
            _handles[key] = h;
            _ids[h] = key;
            ++count;
        } catch (std::exception const &e) {
            NSLog(@"Macintorrent: could not restore %@: %s", file.lastPathComponent, e.what());
        }
    }
    return count;
}

- (void)writeResume:(lt::add_torrent_params const &)params torrentID:(NSString *)torrentID {
    NSError *error;
    if (![data(lt::write_resume_data_buf(params)) writeToURL:[self resumeFile:torrentID] options:NSDataWritingAtomic error:&error]) {
        NSLog(@"Macintorrent: could not save %@: %@", torrentID, error);
    }
}

- (void)requestSave:(lt::torrent_handle const &)h onlyIfChanged:(BOOL)onlyIfChanged {
    using th = lt::torrent_handle;
    auto flags = th::save_info_dict;
    if (onlyIfChanged) {
        flags |= th::if_counters_changed | th::if_download_progress | th::if_config_changed | th::if_state_changed | th::if_metadata_changed;
    }
    h.save_resume_data(flags);
    ++_outstandingSaves;
}

- (void)saveOrder {
    std::vector<std::pair<int, std::string>> order;
    for (auto const &[key, h] : _handles) {
        try {
            int const position = static_cast<int>(h.queue_position());
            order.emplace_back(position < 0 ? INT_MAX : position, key);
        } catch (std::exception const &) {
        }
    }
    std::sort(order.begin(), order.end());
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (auto const &entry : order) [ids addObject:str(entry.second)];
    [ids writeToURL:_orderFile error:nil];
}

- (void)saveModifiedTorrents {
    for (auto const &[key, h] : _handles) {
        try {
            [self requestSave:h onlyIfChanged:YES];
        } catch (std::exception const &) {
        }
    }
    [self saveOrder];
}

- (void)shutdown {
    if (!_session) return;
    [self saveOrder];
    _session->pause();
    [self saveModifiedTorrents];
    auto const deadline = lt::clock_type::now() + lt::seconds(10);
    while (_outstandingSaves > 0 && lt::clock_type::now() < deadline) {
        _session->wait_for_alert(lt::milliseconds(500));
        [self drainAlerts:nil changed:nil];
    }
    try {
        auto state = _session->session_state(lt::session_handle::save_dht_state);
        [data(lt::write_session_params_buf(state, lt::session_handle::save_dht_state)) writeToURL:_sessionFile atomically:YES];
    } catch (std::exception const &e) {
        NSLog(@"Macintorrent: could not save session state: %s", e.what());
    }
    _handles.clear();
    _ids.clear();
    _previews.clear();
    _session.reset();
}

// MARK: Polling

- (BTSnapshot *)poll {
    NSMutableArray<BTEvent *> *events = [NSMutableArray array];
    NSMutableDictionary<NSString *, BTTorrentStatus *> *changed = [NSMutableDictionary dictionary];
    BTSnapshot *snapshot = [BTSnapshot new];
    if (_session) {
        [self drainAlerts:events changed:changed];
        _session->post_torrent_updates();
        _session->post_session_stats();
        snapshot.listenPort = _session->listen_port();
        snapshot.mappedPort = _mappings.empty() ? 0 : _mappings.begin()->second;
    }
    snapshot.changed = changed.allValues;
    snapshot.events = events;
    snapshot.dhtNodes = _dhtNodes;
    snapshot.peerCount = _peerCount;
    snapshot.sessionDownloaded = _downloaded;
    snapshot.sessionUploaded = _uploaded;
    snapshot.hasIncoming = _hasIncoming;
    return snapshot;
}

static std::string mappingKey(lt::portmap_transport transport, lt::port_mapping_t mapping, lt::address const &local) {
    return std::to_string(static_cast<int>(transport)) + "/" + std::to_string(static_cast<int>(mapping)) + "/" + local.to_string();
}

- (void)drainAlerts:(NSMutableArray<BTEvent *> *)events changed:(NSMutableDictionary<NSString *, BTTorrentStatus *> *)changed {
    static int const dhtNodes = lt::find_metric_idx("dht.dht_nodes");
    static int const peers = lt::find_metric_idx("peer.num_peers_connected");
    static int const received = lt::find_metric_idx("net.recv_payload_bytes");
    static int const sent = lt::find_metric_idx("net.sent_payload_bytes");
    static int const incoming = lt::find_metric_idx("net.has_incoming_connections");

    auto emit = [&](BTEventKind kind, NSString *torrentID, std::string const &message) {
        [events addObject:[[BTEvent alloc] initWithKind:kind torrent:torrentID message:str(message)]];
    };

    std::vector<lt::alert *> alerts;
    _session->pop_alerts(&alerts);
    for (lt::alert *a : alerts) {
        if (auto *su = lt::alert_cast<lt::state_update_alert>(a)) {
            for (auto const &st : su->status) {
                if (NSString *key = [self idFor:st.handle]) changed[key] = [[BTTorrentStatus alloc] initWithStatus:st torrentID:key writeError:_writeErrors[key]];
            }
        } else if (auto *ss = lt::alert_cast<lt::session_stats_alert>(a)) {
            auto const c = ss->counters();
            auto metric = [&](int index) -> int64_t { return index >= 0 ? c[index] : 0; };
            _dhtNodes = (NSInteger)metric(dhtNodes);
            _peerCount = (NSInteger)metric(peers);
            _downloaded = metric(received);
            _uploaded = metric(sent);
            _hasIncoming = metric(incoming) != 0;
        } else if (auto *rd = lt::alert_cast<lt::save_resume_data_alert>(a)) {
            _outstandingSaves = std::max(0, _outstandingSaves - 1);
            // Skip torrents that were removed while the save was in flight.
            if (NSString *key = [self idFor:rd->handle]) [self writeResume:rd->params torrentID:key];
        } else if (lt::alert_cast<lt::save_resume_data_failed_alert>(a)) {
            // Includes "not modified", which is the common case.
            _outstandingSaves = std::max(0, _outstandingSaves - 1);
        } else if (auto *mr = lt::alert_cast<lt::metadata_received_alert>(a)) {
            NSString *key = [self idFor:mr->handle];
            if (key && mr->handle.is_valid()) [self requestSave:mr->handle onlyIfChanged:NO];
            if (!key) {
                for (auto const &[previewID, h] : _previews) {
                    if (h == mr->handle) key = str(previewID);
                }
            }
            emit(BTEventKindMetadataReceived, key, "");
        } else if (auto *tf = lt::alert_cast<lt::torrent_finished_alert>(a)) {
            if (NSString *key = [self idFor:tf->handle]) {
                if (tf->handle.is_valid()) [self requestSave:tf->handle onlyIfChanged:NO];
                emit(BTEventKindFinished, key, "");
            }
        } else if (auto *sm = lt::alert_cast<lt::storage_moved_alert>(a)) {
            if (NSString *key = [self idFor:sm->handle]) {
                if (sm->handle.is_valid()) [self requestSave:sm->handle onlyIfChanged:NO];
                emit(BTEventKindStorageMoved, key, sm->storage_path());
            }
        } else if (auto *mf = lt::alert_cast<lt::storage_moved_failed_alert>(a)) {
            // There is no error code when something is in the way.
            emit(BTEventKindStorageMoveFailed, [self idFor:mf->handle], mf->error ? mf->error.message() : "A file with the same name is already there");
        } else if (auto *fe = lt::alert_cast<lt::file_error_alert>(a)) {
            // Shown if the torrent stops because of it, see BTTorrentStatus.
            if (NSString *key = [self idFor:fe->handle]) _writeErrors[key] = str(fe->error.message());
        } else if (auto *te = lt::alert_cast<lt::torrent_error_alert>(a)) {
            emit(BTEventKindError, [self idFor:te->handle], te->error.message());
        } else if (auto *lf = lt::alert_cast<lt::listen_failed_alert>(a)) {
            emit(BTEventKindListenFailed, nil, lf->error.message() + " (port " + std::to_string(lf->port) + ")");
        } else if (auto *pm = lt::alert_cast<lt::portmap_alert>(a)) {
            _mappings[mappingKey(pm->map_transport, pm->mapping, pm->local_address)] = pm->external_port;
        } else if (auto *pe = lt::alert_cast<lt::portmap_error_alert>(a)) {
            _mappings.erase(mappingKey(pe->map_transport, pe->mapping, pe->local_address));
            emit(BTEventKindPortMapFailed, nil, pe->error.message());
        } else if (auto *ip = lt::alert_cast<lt::external_ip_alert>(a)) {
            emit(BTEventKindExternalAddress, nil, ip->external_address.to_string());
        }
    }
}

// MARK: Settings

- (void)applySettings:(NSDictionary<NSString *, id> *)settings {
    if (!_session) return;
    lt::settings_pack pack;
    fill(pack, settings);
    // libtorrent drops its port mappings in these cases without saying so.
    auto const &interfaces = pack.get_str(lt::settings_pack::listen_interfaces);
    if (interfaces != _listenInterfaces || !pack.get_bool(lt::settings_pack::enable_upnp)) _mappings.clear();
    _listenInterfaces = interfaces;
    _session->apply_settings(std::move(pack));
}

- (void)refreshNetworkAndMapPorts:(BOOL)mapPorts {
    if (!_session) return;
    if (mapPorts) _mappings.clear();
    _session->reopen_network_sockets(mapPorts ? lt::session_handle::reopen_map_ports : lt::reopen_network_flags_t{});
}

- (void)reconnectPeers {
    if (!_session) return;
    _session->pause();
    _session->resume();
}

- (void)applyPerTorrentMaxConnections:(NSInteger)maxConnections maxUploads:(NSInteger)maxUploads enablePEX:(BOOL)enablePEX {
    for (auto const &[key, h] : _handles) {
        try {
            h.set_max_connections((int)maxConnections);
            h.set_max_uploads((int)maxUploads);
            h.set_flags(enablePEX ? lt::torrent_flags_t{} : lt::torrent_flags::disable_pex, lt::torrent_flags::disable_pex);
        } catch (std::exception const &) {
        }
    }
    for (auto const &[key, h] : _previews) {
        try {
            h.set_flags(enablePEX ? lt::torrent_flags_t{} : lt::torrent_flags::disable_pex, lt::torrent_flags::disable_pex);
        } catch (std::exception const &) {
        }
    }
}

- (BOOL)isPEXEnabledForTorrent:(NSString *)torrentID {
    __block BOOL result = NO;
    [self with:torrentID do:^(lt::torrent_handle &h) {
        result = !(h.flags() & lt::torrent_flags::disable_pex);
    }];
    return result;
}

- (void)setBlocklist:(BTBlocklist *)blocklist {
    if (_session) _session->set_ip_filter(blocklist ? [blocklist filter] : lt::ip_filter{});
}

// MARK: Adding and removing

- (NSString *)add:(lt::add_torrent_params)atp options:(BTAddOptions *)options error:(NSError **)error {
    if (!_session) {
        if (error) *error = makeError(@"The engine is not running.");
        return nil;
    }
    using namespace lt::torrent_flags;
    atp.save_path = path(options.savePath);
    atp.max_connections = (int)options.maxConnections;
    atp.max_uploads = (int)options.maxUploads;
    atp.storage_mode = options.preallocate ? lt::storage_mode_allocate : lt::storage_mode_sparse;
    if (options.filePriorities.count > 0) {
        atp.file_priorities.clear();
        for (NSNumber *p in options.filePriorities) atp.file_priorities.emplace_back(static_cast<std::uint8_t>(p.unsignedCharValue));
    }
    atp.flags |= update_subscribe | apply_ip_filter | duplicate_is_error | need_save_resume;
    atp.flags &= ~(paused | auto_managed);
    if (options.paused) atp.flags |= paused;
    else atp.flags |= paused | auto_managed; // the queue starts it when there is a free slot
    if (options.sequential) atp.flags |= sequential_download;
    if (options.skipHashCheck) atp.flags |= seed_mode;
    if (!options.enablePEX) atp.flags |= disable_pex;
    try {
        auto ignored = attachIgnoredPeers(atp);
        auto h = _session->add_torrent(std::move(atp));
        NSString *key = NSUUID.UUID.UUIDString;
        _ignored[cpp(key)] = ignored;
        _handles[cpp(key)] = h;
        _ids[h] = cpp(key);
        [self requestSave:h onlyIfChanged:NO];
        return key;
    } catch (lt::system_error const &e) {
        setAddError(error, e);
        return nil;
    } catch (std::exception const &e) {
        setError(error, e);
        return nil;
    }
}

- (NSString *)addTorrentData:(NSData *)d options:(BTAddOptions *)options error:(NSError **)error {
    try {
        return [self add:lt::load_torrent_buffer(span(d)) options:options error:error];
    } catch (std::exception const &e) {
        setError(error, e);
        return nil;
    }
}

- (NSString *)addMagnet:(NSString *)magnet options:(BTAddOptions *)options error:(NSError **)error {
    try {
        return [self add:lt::parse_magnet_uri(cpp(magnet)) options:options error:error];
    } catch (std::exception const &e) {
        setError(error, e);
        return nil;
    }
}

- (NSString *)beginMagnetPreview:(NSString *)magnet enablePEX:(BOOL)enablePEX error:(NSError **)error {
    if (!_session) {
        if (error) *error = makeError(@"The engine is not running.");
        return nil;
    }
    try {
        auto atp = lt::parse_magnet_uri(cpp(magnet));
        using namespace lt::torrent_flags;
        atp.save_path = path(NSTemporaryDirectory());
        atp.file_priorities.clear();
        atp.flags |= default_dont_download | duplicate_is_error;
        atp.flags &= ~(paused | auto_managed | update_subscribe);
        if (!enablePEX) atp.flags |= disable_pex;
        auto h = _session->add_torrent(std::move(atp));
        NSString *key = NSUUID.UUID.UUIDString;
        _previews[cpp(key)] = h;
        return key;
    } catch (lt::system_error const &e) {
        setAddError(error, e);
        return nil;
    } catch (std::exception const &e) {
        setError(error, e);
        return nil;
    }
}

- (NSString *)commitPreview:(NSString *)previewID options:(BTAddOptions *)options error:(NSError **)error {
    auto it = _previews.find(cpp(previewID));
    if (it == _previews.end() || !it->second.is_valid()) {
        if (error) *error = makeError(@"The magnet link is no longer active.");
        return nil;
    }
    auto h = it->second;
    lt::add_torrent_params atp;
    try {
        auto const st = h.status();
        atp.info_hashes = st.info_hashes;
        atp.name = st.name;
        // The hashes are needed because v2 piece layers live outside the info dictionary.
        if (auto ti = h.torrent_file_with_hashes()) atp.ti = ti;
        for (auto const &t : h.trackers()) {
            atp.trackers.push_back(t.url);
            atp.tracker_tiers.push_back(t.tier);
        }
        for (auto const &s : h.url_seeds()) atp.url_seeds.push_back(s);
        // Hand over the peers already found so the download starts right away.
        std::vector<lt::peer_info> peers;
        h.get_peer_info(peers);
        for (auto const &p : peers) {
            if ((p.flags & lt::peer_info::outgoing_connection) && !(p.flags & lt::peer_info::i2p_socket)) atp.peers.push_back(p.remote_endpoint());
        }
    } catch (std::exception const &e) {
        setError(error, e);
        return nil;
    }
    [self cancelPreview:previewID];
    return [self add:std::move(atp) options:options error:error];
}

- (void)cancelPreview:(NSString *)previewID {
    auto it = _previews.find(cpp(previewID));
    if (it == _previews.end()) return;
    if (_session && it->second.is_valid()) _session->remove_torrent(it->second, lt::session_handle::delete_partfile);
    _previews.erase(it);
}

- (void)removeTorrent:(NSString *)torrentID {
    auto it = _handles.find(cpp(torrentID));
    if (it == _handles.end()) return;
    auto h = it->second;
    _ids.erase(h);
    _ignored.erase(cpp(torrentID));
    [_writeErrors removeObjectForKey:torrentID];
    _handles.erase(it);
    if (_session && h.is_valid()) _session->remove_torrent(h, lt::session_handle::delete_partfile);
    [NSFileManager.defaultManager removeItemAtURL:[self resumeFile:torrentID] error:nil];
}

// MARK: Per-torrent control

- (void)pause:(NSString *)torrentID {
    [self with:torrentID do:^(lt::torrent_handle &h) {
        h.unset_flags(lt::torrent_flags::auto_managed);
        h.pause();
    }];
}

- (void)resume:(NSString *)torrentID {
    [self with:torrentID do:^(lt::torrent_handle &h) {
        h.clear_error();
        // Set by recheck and by a failed write.
        h.unset_flags(lt::torrent_flags::stop_when_ready | lt::torrent_flags::upload_mode);
        h.set_flags(lt::torrent_flags::auto_managed);
    }];
}

- (void)forceStart:(NSString *)torrentID {
    [self with:torrentID do:^(lt::torrent_handle &h) {
        h.clear_error();
        h.unset_flags(lt::torrent_flags::auto_managed | lt::torrent_flags::stop_when_ready | lt::torrent_flags::upload_mode);
        h.resume();
    }];
}

- (void)recheck:(NSString *)torrentID {
    [self with:torrentID do:^(lt::torrent_handle &h) {
        h.clear_error();
        h.force_recheck();
        // A paused torrent would never get round to checking. stop_when_ready pauses it again after.
        auto const flags = h.flags();
        if ((flags & lt::torrent_flags::paused) && !(flags & lt::torrent_flags::auto_managed)) {
            h.set_flags(lt::torrent_flags::stop_when_ready);
            h.resume();
        }
    }];
}

- (void)reannounce:(NSString *)torrentID {
    [self with:torrentID do:^(lt::torrent_handle &h) {
        h.force_reannounce();
        h.force_dht_announce();
        h.force_lsd_announce();
    }];
}

- (void)setSequential:(BOOL)on torrent:(NSString *)torrentID {
    [self with:torrentID do:^(lt::torrent_handle &h) {
        h.set_flags(on ? lt::torrent_flags::sequential_download : lt::torrent_flags_t{}, lt::torrent_flags::sequential_download);
    }];
}

- (void)setSuperSeeding:(BOOL)on torrent:(NSString *)torrentID {
    [self with:torrentID do:^(lt::torrent_handle &h) {
        h.set_flags(on ? lt::torrent_flags::super_seeding : lt::torrent_flags_t{}, lt::torrent_flags::super_seeding);
    }];
}

- (void)setDownloadLimit:(NSInteger)down uploadLimit:(NSInteger)up torrent:(NSString *)torrentID {
    [self with:torrentID do:^(lt::torrent_handle &h) {
        // The largest int means "no limit" to libtorrent, so stay below it.
        constexpr NSInteger most = 2'000'000'000;
        h.set_download_limit(down > 0 ? (int)std::min(down, most) : -1);
        h.set_upload_limit(up > 0 ? (int)std::min(up, most) : -1);
    }];
}

- (void)setPriority:(NSInteger)priority files:(NSArray<NSNumber *> *)indexes torrent:(NSString *)torrentID {
    [self with:torrentID do:^(lt::torrent_handle &h) {
        // One by one, because reading them all back misses changes that are still being applied.
        for (NSNumber *n in indexes) {
            h.file_priority(lt::file_index_t(n.intValue), lt::download_priority_t(static_cast<std::uint8_t>(priority)));
        }
    }];
}

- (BOOL)moveStorage:(NSString *)torrentID toPath:(NSString *)destination {
    __block BOOL started = NO;
    [self with:torrentID do:^(lt::torrent_handle &h) {
        // libtorrent would find the torrent's own files there and call it a conflict.
        auto const st = h.status(lt::torrent_handle::query_save_path);
        if (!st.moving_storage && [str(st.save_path).stringByStandardizingPath isEqualToString:destination.stringByStandardizingPath]) return;
        // Never overwrite something that already exists at the destination.
        h.move_storage(path(destination), lt::move_flags_t::fail_if_exist);
        started = YES;
    }];
    return started;
}

- (void)moveInQueue:(NSArray<NSString *> *)torrentIDs by:(NSInteger)direction {
    // Finished torrents have no position. Magnet previews do, and count towards the end.
    std::vector<std::pair<int, lt::torrent_handle>> moving;
    int last = -1;
    try {
        for (auto const *handles : {&_handles, &_previews}) {
            for (auto const &[key, h] : *handles) if (h.is_valid()) last = std::max(last, static_cast<int>(h.queue_position()));
        }
        for (NSString *torrentID in torrentIDs) {
            auto h = [self handle:torrentID];
            int const position = h ? static_cast<int>(h->queue_position()) : -1;
            if (position >= 0) moving.emplace_back(position, *h);
        }
        std::sort(moving.begin(), moving.end(), [](auto const &a, auto const &b) { return a.first < b.first; });
        // Start from the end they move towards, so that they don't overtake each other.
        if (direction == 1 || direction <= -2) std::reverse(moving.begin(), moving.end());
        // The best place still free: those already packed against the end stay put.
        int limit = direction < 0 ? 0 : last;
        for (auto const &[position, h] : moving) {
            if (direction <= -2) h.queue_position_top();
            else if (direction >= 2) h.queue_position_bottom();
            else if (direction == -1) {
                if (position > limit) h.queue_position_up();
                limit = position > limit ? position : limit + 1;
            } else if (direction == 1) {
                if (position < limit) h.queue_position_down();
                limit = position < limit ? position : limit - 1;
            }
        }
    } catch (std::exception const &e) {
        NSLog(@"Macintorrent: could not change the queue: %s", e.what());
    }
}

- (void)addTracker:(NSString *)url torrent:(NSString *)torrentID {
    [self with:torrentID do:^(lt::torrent_handle &h) {
        int tier = 0;
        for (auto const &t : h.trackers()) tier = std::max(tier, int(t.tier) + 1);
        lt::announce_entry entry(cpp(url));
        entry.tier = static_cast<std::uint8_t>(std::min(tier, 255));
        h.add_tracker(entry);
    }];
}

- (void)removeTracker:(NSString *)url torrent:(NSString *)torrentID {
    [self with:torrentID do:^(lt::torrent_handle &h) {
        auto trackers = h.trackers();
        std::string const target = cpp(url);
        std::erase_if(trackers, [&](auto const &t) { return t.url == target; });
        h.replace_trackers(trackers);
    }];
}

- (BOOL)addPeer:(NSString *)address port:(NSInteger)port torrent:(NSString *)torrentID {
    lt::error_code ec;
    auto const addr = lt::make_address(cpp(address), ec);
    if (ec || port < 1 || port > 65535) return NO;
    [self with:torrentID do:^(lt::torrent_handle &h) {
        h.connect_peer(lt::tcp::endpoint(addr, static_cast<std::uint16_t>(port)));
    }];
    return YES;
}

- (void)ignorePeers:(NSArray<NSString *> *)addresses torrent:(NSString *)torrentID {
    auto it = _ignored.find(cpp(torrentID));
    if (it == _ignored.end()) return;
    for (NSString *address in addresses) {
        if (auto ep = parseEndpoint(cpp(address))) it->second->add(*ep);
    }
}

- (void)allowIgnoredPeersForTorrent:(NSString *)torrentID {
    auto it = _ignored.find(cpp(torrentID));
    if (it == _ignored.end()) return;
    auto const peers = it->second->clear();
    [self with:torrentID do:^(lt::torrent_handle &h) {
        // Failures only get forgiven for peers that come from a tracker.
        for (auto const &[address, port] : peers) h.connect_peer({address, port}, lt::peer_info::tracker);
    }];
}

- (NSInteger)ignoredCandidateCountForTorrent:(NSString *)torrentID {
    auto it = _ignored.find(cpp(torrentID));
    return it == _ignored.end() ? 0 : (NSInteger)it->second->candidates();
}

- (NSInteger)ignoredPeerCountForTorrent:(NSString *)torrentID {
    auto it = _ignored.find(cpp(torrentID));
    return it == _ignored.end() ? 0 : (NSInteger)it->second->size();
}

// MARK: Details

- (BTMetainfo *)metainfoForTorrent:(NSString *)torrentID {
    __block BTMetainfo *result;
    [self with:torrentID do:^(lt::torrent_handle &h) {
        auto ti = h.torrent_file();
        if (!ti) return;
        lt::add_torrent_params atp;
        atp.ti = std::const_pointer_cast<lt::torrent_info>(ti);
        atp.comment = ti->comment();
        atp.created_by = ti->creator();
        atp.creation_date = ti->creation_date();
        for (auto const &t : h.trackers()) atp.trackers.push_back(t.url);
        result = [[BTMetainfo alloc] initWithParams:atp];
    }];
    return result;
}

- (NSArray<BTFile *> *)filesForTorrent:(NSString *)torrentID {
    NSMutableArray<BTFile *> *files = [NSMutableArray array];
    [self with:torrentID do:^(lt::torrent_handle &h) {
        auto ti = h.torrent_file();
        if (!ti) return;
        auto const &layout = ti->layout();
        auto const renamed = h.status(lt::torrent_handle::query_renamed_files).renamed_files;
        auto const progress = h.file_progress();
        auto const priorities = h.get_file_priorities();
        for (auto i : layout.file_range()) {
            if (layout.pad_file_at(i)) continue;
            size_t const n = static_cast<size_t>(static_cast<int>(i));
            [files addObject:[[BTFile alloc] initWithIndex:(NSInteger)n
                                                      path:str(renamed.file_path(layout, i))
                                                      size:layout.file_size(i)
                                                      done:n < progress.size() ? progress[n] : 0
                                                  priority:n < priorities.size() ? static_cast<std::uint8_t>(priorities[n]) : 4]];
        }
    }];
    return files;
}

- (NSArray<BTPeer *> *)peersForTorrent:(NSString *)torrentID {
    NSMutableArray<BTPeer *> *result = [NSMutableArray array];
    [self with:torrentID do:^(lt::torrent_handle &h) {
        std::vector<lt::peer_info> peers;
        h.get_peer_info(peers);
        for (auto const &p : peers) {
            if (p.flags & (lt::peer_info::connecting | lt::peer_info::handshake)) continue;
            [result addObject:[[BTPeer alloc] initWithPeer:p]];
        }
    }];
    return result;
}

- (NSArray<BTTracker *> *)trackersForTorrent:(NSString *)torrentID {
    NSMutableArray<BTTracker *> *result = [NSMutableArray array];
    [self with:torrentID do:^(lt::torrent_handle &h) {
        for (auto const &t : h.trackers()) [result addObject:[[BTTracker alloc] initWithEntry:t]];
    }];
    return result;
}

- (NSData *)pieceMapForTorrent:(NSString *)torrentID {
    NSMutableData *map = [NSMutableData data];
    [self with:torrentID do:^(lt::torrent_handle &h) {
        auto ti = h.torrent_file();
        if (!ti) return;
        map.length = (NSUInteger)ti->num_pieces();
        auto *bytes = static_cast<std::uint8_t *>(map.mutableBytes);
        auto const st = h.status(lt::torrent_handle::query_pieces);
        for (int i = 0; i < ti->num_pieces(); ++i) {
            // The bitfield is empty for a seed.
            bool const have = st.is_seeding || (i < st.pieces.size() && st.pieces.get_bit(lt::piece_index_t(i)));
            bytes[i] = have ? 2 : 0;
        }
        for (auto const &p : h.get_download_queue()) {
            int const i = static_cast<int>(p.piece_index);
            if (i < ti->num_pieces() && bytes[i] == 0) bytes[i] = 1;
        }
    }];
    return map;
}

- (NSString *)magnetLinkForTorrent:(NSString *)torrentID {
    __block NSString *link;
    [self with:torrentID do:^(lt::torrent_handle &h) {
        auto const st = h.status(lt::torrent_handle::query_name);
        lt::add_torrent_params atp;
        atp.info_hashes = st.info_hashes;
        atp.name = st.name;
        for (auto const &t : h.trackers()) atp.trackers.push_back(t.url);
        link = str(lt::make_magnet_uri(atp));
    }];
    return link;
}

- (NSData *)torrentFileForTorrent:(NSString *)torrentID error:(NSError **)error {
    auto h = [self handle:torrentID];
    if (!h) {
        if (error) *error = makeError(@"The torrent is no longer in your list.");
        return nil;
    }
    try {
        auto ti = h->torrent_file_with_hashes();
        if (!ti) {
            if (error) *error = makeError(@"The torrent’s metadata hasn’t been downloaded yet.");
            return nil;
        }
        lt::add_torrent_params atp;
        atp.ti = ti;
        atp.comment = ti->comment();
        atp.created_by = ti->creator();
        atp.creation_date = ti->creation_date();
        for (auto const &t : h->trackers()) {
            atp.trackers.push_back(t.url);
            atp.tracker_tiers.push_back(t.tier);
        }
        for (auto const &s : h->url_seeds()) atp.url_seeds.push_back(s);
        return data(lt::write_torrent_file_buf(atp, {}));
    } catch (std::exception const &e) {
        setError(error, e);
        return nil;
    }
}

// MARK: Creating torrents

+ (NSData *)createTorrentWithOptions:(BTCreateOptions *)options progress:(BOOL (NS_NOESCAPE ^)(double))progress error:(NSError **)error {
    struct cancelled : std::exception {
        char const *what() const noexcept override { return "Cancelled"; }
    };
    try {
        lt::create_flags_t flags{};
        if (options.format == BTTorrentFormatV1) flags = lt::create_torrent::v1_only;
        if (options.format == BTTorrentFormatV2) flags = lt::create_torrent::v2_only;
        std::string const source = path(options.sourcePath.stringByStandardizingPath);
        auto files = lt::list_files(source, [](std::string const &p) {
            return p.size() < 9 || p.compare(p.size() - 9, 9, ".DS_Store") != 0;
        }, flags);
        lt::create_torrent ct(std::move(files), (int)options.pieceSize, flags);
        ct.set_creator(("Macintorrent " + appVersion()).c_str());
        ct.set_creation_date(std::time(nullptr));
        if (options.comment.length) ct.set_comment(cpp(options.comment).c_str());
        ct.set_priv(options.isPrivate);
        int tier = 0;
        for (NSArray<NSString *> *urls in options.trackerTiers) {
            for (NSString *url in urls) ct.add_tracker(cpp(url), tier);
            ++tier;
        }
        for (NSString *url in options.webSeeds) ct.add_url_seed(cpp(url));

        lt::settings_pack settings;
        settings.set_int(lt::settings_pack::hashing_threads, (int)std::max<NSUInteger>(2, NSProcessInfo.processInfo.activeProcessorCount / 2));
        double const total = std::max(1, ct.num_pieces());
        lt::error_code ec;
        lt::set_piece_hashes(ct, path(options.sourcePath.stringByStandardizingPath.stringByDeletingLastPathComponent), settings,
                             [&](lt::piece_index_t i) {
                                 if (!progress((static_cast<int>(i) + 1) / total)) throw cancelled{};
                             }, ec);
        if (ec) {
            if (error) *error = makeError(str(ec.message()));
            return nil;
        }
        return data(ct.generate_buf());
    } catch (cancelled const &) {
        if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil];
        return nil;
    } catch (std::exception const &e) {
        setError(error, e);
        return nil;
    }
}

@end
