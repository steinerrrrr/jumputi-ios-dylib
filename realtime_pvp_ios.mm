// Real-Time PvP (Milestone 1 — Cross-Play / iOS-to-Android) for Jumputi Heroes iOS.
// Included directly from JumputiEN.mm so GitHub Actions builds a single JumputiEN.dylib.

#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <sys/mman.h>
#include <atomic>
#include <deque>
#include <unordered_map>
#include <cstring>
#include <cstdlib>
#include <cstdio>

// Expects gLocalPlayerId, gLocalPlayerName, RtPvpEnabled(), RtPvpServerOrigin(), JLog(), JSTR() from JumputiEN.mm.

namespace rt_pvp {

struct InputData {
    uint8_t raw[64];

    InputData() { memset(raw, 0, sizeof(raw)); }

    int32_t seq() const {
        int32_t v = 0;
        memcpy(&v, raw + 0x00, 4);
        return v;
    }
    void set_seq(int32_t v) { memcpy(raw + 0x00, &v, 4); }

    int32_t type() const {
        int32_t v = 0;
        memcpy(&v, raw + 0x04, 4);
        return v;
    }
    void set_type(int32_t v) { memcpy(raw + 0x04, &v, 4); }

    int32_t val() const {
        int32_t v = 0;
        memcpy(&v, raw + 0x08, 4);
        return v;
    }
    void set_val(int32_t v) { memcpy(raw + 0x08, &v, 4); }

    int32_t sender_id() const {
        int32_t v = 0;
        memcpy(&v, raw + 0x20, 4);
        return v;
    }
    void set_sender_id(int32_t v) { memcpy(raw + 0x20, &v, 4); }

    int32_t x() const {
        int32_t v = 0;
        memcpy(&v, raw + 0x28, 4);
        return v;
    }
    void set_x(int32_t v) { memcpy(raw + 0x28, &v, 4); }

    int32_t y() const {
        int32_t v = 0;
        memcpy(&v, raw + 0x2c, 4);
        return v;
    }
    void set_y(int32_t v) { memcpy(raw + 0x2c, &v, 4); }

    int8_t char_idx() const { return (int8_t)raw[0x34]; }
    void set_char_idx(int8_t v) { raw[0x34] = (uint8_t)v; }

    int8_t support_idx() const { return (int8_t)raw[0x35]; }
    void set_support_idx(int8_t v) { raw[0x35] = (uint8_t)v; }

    int8_t transform_idx() const { return (int8_t)raw[0x36]; }
    void set_transform_idx(int8_t v) { raw[0x36] = (uint8_t)v; }

    int8_t target_idx() const { return (int8_t)raw[0x37]; }
    void set_target_idx(int8_t v) { raw[0x37] = (uint8_t)v; }
};

struct QueuedRemoteAction {
    int32_t turn_no = 1;
    InputData pkt;
};

struct State {
    std::mutex mu;
    std::atomic<bool> active_atomic{false};
    std::atomic<bool> local_auto_atomic{false};
    bool active = false;
    bool is_host = false;
    bool auto_allowed = false;
    bool local_auto_enabled = false;
    bool replaying_remote = false;
    bool injecting_local_timeout = false;
    bool in_battle = false;
    int32_t local_timed_out_turn = 0;
    int32_t local_timeout_sent_turn = 0;
    int32_t remote_timed_out_turn = 0;
    int32_t remote_completed_turn = 0;
    int32_t streamed_actions_this_turn = 0;
    int32_t turn_ready_notified_for = 0;
    bool poll_running = false;

    std::string room_code;
    std::string visibility;
    int64_t local_player_id = 0;
    std::string local_player_name;
    int64_t opponent_id = 0;
    std::string opponent_name;
    std::string opponent_party_json;
    uint32_t rng_seed = 0;
    int64_t first_player_id = 0;
    int32_t first_side = 0;
    int32_t turn_number = 1;
    int64_t active_player_id = 0;
    int32_t turn_remaining = 10;
    int32_t ready_remaining = 30;
    bool both_ready = false;
    int64_t last_event_id = 0;
    int32_t last_sent_seq = -1;
    double last_replay_ts = 0.0;
    double local_timeout_cooldown = 0.0;

    std::vector<InputData> local_actions;
    std::deque<QueuedRemoteAction> remote_actions;
    std::unordered_map<int32_t, std::string> remote_turn_hashes;

    void reset_locked() {
        active = false;
        active_atomic.store(false, std::memory_order_release);
        is_host = false;
        auto_allowed = false;
        local_auto_enabled = false;
        local_auto_atomic.store(false, std::memory_order_release);
        replaying_remote = false;
        injecting_local_timeout = false;
        in_battle = false;
        local_timed_out_turn = 0;
        local_timeout_sent_turn = 0;
        remote_timed_out_turn = 0;
        remote_completed_turn = 0;
        streamed_actions_this_turn = 0;
        turn_ready_notified_for = 0;
        poll_running = false;
        room_code.clear();
        visibility.clear();
        local_player_id = 0;
        local_player_name.clear();
        opponent_id = 0;
        opponent_name.clear();
        opponent_party_json.clear();
        rng_seed = 0;
        first_player_id = 0;
        first_side = 0;
        turn_number = 1;
        active_player_id = 0;
        turn_remaining = 10;
        ready_remaining = 30;
        both_ready = false;
        last_event_id = 0;
        last_sent_seq = -1;
        last_replay_ts = 0.0;
        local_timeout_cooldown = 0.0;
        local_actions.clear();
        remote_actions.clear();
        remote_turn_hashes.clear();
    }
};

static State g_state;

}  // namespace rt_pvp

struct LobbyCardEntry {
    std::string room_code;
    std::string visibility;
    int64_t player_id = 0;
    std::string player_name;
    int32_t player_rank = 1;
    int32_t current_point = 0;
    int32_t power = 0;
    int32_t emblem_id = 1001;
    int32_t tower_emblem_id = 0;
    bool is_tower_emblem = false;
    std::string icon_filename;
    std::string party_info_json;
    int32_t wins = 0;
    int32_t losses = 0;
    int32_t streak = 0;
    bool is_self = false;
    void *rival_model = nullptr;
};

static intptr_t g_rt_slide = 0;
static bool g_rt_hooks_installed = false;
static bool g_rt_lobby_browser_mode = false;
static bool g_rt_lobby_auto_open_pending = false;
static bool g_rt_picker_launch_pending = false;
static bool g_rt_picker_ready_bypass = false;
static bool g_rt_picker_ready_confirmed = false;
static bool g_rt_local_ended = false;
static int32_t g_pending_remote_win_result = 0;
static int32_t g_forced_pvp_result = 0;
static bool g_suppress_complete_report = false;
static void *g_active_pvp_scene = nullptr;
static int32_t g_last_completed_turn_hook = 0;
static int32_t g_rt_lobby_page = 0;
static void *g_rt_prev_page_node = nullptr;
static void *g_rt_next_page_node = nullptr;
static NSDictionary *g_latest_opp_dict = nil;
static NSDictionary *g_self_host_lobby_dict = nil;
static bool g_picker_from_battle_start = false;
static void *g_active_pvp_top_view = nullptr;
static void *g_active_rival_view = nullptr;
static void *g_active_picker_view = nullptr;
static void *g_picker_pending_x1 = nullptr;
static void *g_picker_pending_x2 = nullptr;
static void *g_picker_pending_touch = nullptr;
static void *g_picker_pending_evt = nullptr;
static void *g_selected_lobby_rival = nullptr;
static std::mutex g_lobbies_mu;
static std::vector<LobbyCardEntry> g_rt_lobbies;

// =========================================================================
// iOS v8.6.4 Mach-O Addresses (Base VA 0x100000000, add g_rt_slide)
// =========================================================================
namespace yds_va {
static constexpr uintptr_t kOperatorNew             = 0x101e63108;
static constexpr uintptr_t kOperatorDelete          = 0x101e630d8;
static constexpr uintptr_t kDynamicCast             = 0x101e631e0;
static constexpr uintptr_t kTypeinfoSSNode          = 0x1025a41c8;
static constexpr uintptr_t kTypeinfoSSLabel         = 0x1025a41f8;
static constexpr uintptr_t kTypeinfoCCNode          = 0x10236e410;
static constexpr uintptr_t kTypeinfoUIInputComp     = 0x1025a6850;
static constexpr uintptr_t kRefRetain               = 0x100521124;
static constexpr uintptr_t kRefRelease              = 0x100521134;
static constexpr uintptr_t kStdStringCstrAssign     = 0x101e62c04;
static constexpr uintptr_t kStdStringCstrConstruct  = 0x100b9f7a0;

static constexpr uintptr_t kCCNodeCreate            = 0x100474540;
static constexpr uintptr_t kCCSpriteCreate          = 0x1004d5ce0;
static constexpr uintptr_t kCCSpriteCreateWithTex   = 0x1004d5a70;
static constexpr uintptr_t kCCTexture2DCtor          = 0x1004fe024;
static constexpr uintptr_t kCCTexture2DInitWithData  = 0x1004fe1b0;
static constexpr uintptr_t kCCLabelCreateWithTTF    = 0x10049dfa0;
static constexpr uintptr_t kCCMenuCreate            = 0x1004c1634;
static constexpr uintptr_t kCCMenuItemSpriteCreate  = 0x1004c2d78;
static constexpr uintptr_t kCCMenuItemSetNormalImg  = 0x1004c293c;
static constexpr uintptr_t kCCMenuItemSetSelImg     = 0x1004c29f8;
static constexpr uintptr_t kVtCCMenuItemSprite      = 0x102377a38;

static constexpr uintptr_t kDirectorGetInstance     = 0x10045428c;
static constexpr uintptr_t kDefaultTransInstPtr     = 0x102823a60;
static constexpr uintptr_t kDefaultTransPushTo      = 0x100c5c950;
static constexpr uintptr_t kDefaultTransPop         = 0x100c5dde0;
static constexpr uintptr_t kHeaderViewInstPtr       = 0x1028d29e0;
static constexpr uintptr_t kMapAssign               = 0x1008c53b8;
static constexpr uintptr_t kVecTeamMemberCopyAssign = 0x10096a2b0;
static constexpr uintptr_t kSortieSetEnemyLegend    = 0x100e62da0;
static constexpr uintptr_t kHeaderViewSetCaption    = 0x10116327c;

static constexpr uintptr_t kCCBInitSingleton        = 0x1012c2100;
static constexpr uintptr_t kCCBCtxString            = 0x102a1ae78;
static constexpr uintptr_t kCCBLoadFile             = 0x100679c60;
static constexpr uintptr_t kFontSetColor            = 0x10086cafc;

static constexpr uintptr_t kSSNodeFind              = 0x100da73e4;
static constexpr uintptr_t kSSLabelFind             = 0x10066f1ec;
static constexpr uintptr_t kSSButtonFind            = 0x1006d43c4;
static constexpr uintptr_t kLabelSetString          = 0x100c7389c;

static constexpr uintptr_t kPvPInfoGetInstance      = 0x10130d498;
static constexpr uintptr_t kPvPInfoTrainingByte     = 0x102a32385;
static constexpr uintptr_t kPlayerModelGetInstance  = 0x1013032f0;
static constexpr uintptr_t kPlayerModelNameOff      = 0x98;
static constexpr uintptr_t kPlayerModelIdOff        = 0x50;
static constexpr uintptr_t kPlayerModelCurSeq       = 0x102a31ac0;
static constexpr uintptr_t kUnitGetSeq              = 0x100dd16c8; // UnitModel::getSeq() -> folder_unit_no

static constexpr uintptr_t kRivalModelCreateFromMap = 0x10095c644;
static constexpr uintptr_t kUnitBTUpdatePvpRivals   = 0x101267ac0;
static constexpr uintptr_t kValueFromInt            = 0x100450a10;
static constexpr uintptr_t kValueFromBool           = 0x100450a60;
static constexpr uintptr_t kValueFromStr            = 0x100450b20;
static constexpr uintptr_t kValueFromVec            = 0x100450b24;
static constexpr uintptr_t kValueFromMap            = 0x100450c08;
static constexpr uintptr_t kValueDtor               = 0x1004509dc;
static constexpr uintptr_t kValueMapIndex           = 0x1004cf938;
static constexpr uintptr_t kValueMapDtor            = 0x1004d1274;
static constexpr uintptr_t kValueVecPush            = 0x100e62de4;
static constexpr uintptr_t kValueVecDtor            = 0x1004d1478;

static constexpr uintptr_t kSelectRivalViewCreate   = 0x100ba1d98;
static constexpr uintptr_t kRivalPartyViewCreate    = 0x1011dcd60;
static constexpr uintptr_t kTeamPickerViewCreate    = 0x1008e4134;
static constexpr uintptr_t kPvPTeamsForPickerVec    = 0x10130efd8;

static constexpr uintptr_t kGlobalBattleFieldPtr    = 0x1027d0090;
static constexpr uintptr_t kGlobalBattleScenePtr    = 0x102a5a3f8;
static constexpr uintptr_t kParamGet                = 0x101209b60;
static constexpr uintptr_t kParamGetInt             = 0x100b14208;
static constexpr uintptr_t kParamXorKeyFn           = 0x1006f4fac;
static constexpr uintptr_t kRandomGenGetInstance    = 0x10121b014;
static constexpr uintptr_t kRandomGenInitialize     = 0x10121af70;
static constexpr uintptr_t kPVPNodeUpdateFirstSide  = 0x1006f1bdc;
static constexpr uintptr_t kPVPNodeGetCurSideChar   = 0x1006f2198;
static constexpr uintptr_t kAreaGetCurrentFloor     = 0x100d157fc;
static constexpr uintptr_t kAbilitySetUpSkillsBase  = 0x10100239c;
static constexpr uintptr_t kSkillInvokedDataDtor    = 0x10073ce94;
static constexpr uintptr_t kPVPEnemyToTransformUnit = 0x100768bd0;
static constexpr uintptr_t kPuzzlePreviewFix        = 0x1007cda24;
static constexpr uintptr_t kPlayerInputDequePush    = 0x1007b7c18;
static constexpr uintptr_t kPlayerInputStopCpu      = 0x1007b6878;

// Vtable base addresses
static constexpr uintptr_t kVtPvPTopView            = 0x1024453e0;
static constexpr uintptr_t kVtPvPSelectRivalView    = 0x102448aa8;
static constexpr uintptr_t kVtPvPTeamPickerView     = 0x1023e0ac8;
static constexpr uintptr_t kVtPvPTeamPickerTouch    = 0x1023e11e0;
static constexpr uintptr_t kVtPVPBattleSceneBase    = 0x1023dde80;
static constexpr uintptr_t kVtPVPBattleSceneBase1   = 0x1023de208;
static constexpr uintptr_t kVtPVPBattleSceneBase2   = 0x1023de2c0;
static constexpr uintptr_t kVtPVPBattleStartState   = 0x1024b8a58;
static constexpr uintptr_t kVtPVPDecideFirstState   = 0x102580608;
static constexpr uintptr_t kVtPVPAbilitySkillState  = 0x1024e5f20;
static constexpr uintptr_t kVtPVPPlayerInputState   = 0x1024b8c38;
static constexpr uintptr_t kVtPVPEnemyInputState    = 0x1024b9280;
static constexpr uintptr_t kVtPVPActionEndState     = 0x102532128;
static constexpr uintptr_t kVtPVPPartyActionEndState= 0x1025321e8;
static constexpr uintptr_t kVtPVPEnemyActionEndState= 0x1025322a8;
static constexpr uintptr_t kVtPVPResultState        = 0x1024b96d0;
static constexpr uintptr_t kPartyNodeGet            = 0x1006f1f08;
static constexpr uintptr_t kPartyGetCurrentHp       = 0x100f155ec;
static constexpr uintptr_t kFloorNodeGet            = 0x1006f2058;
static constexpr uintptr_t kFloorGetMaxHp           = 0x10072478c;
static constexpr uintptr_t kTypeinfoFloorNode       = 0x1023f1990;
static constexpr uintptr_t kTypeinfoPartyNode       = 0x102495468;
static constexpr uintptr_t kTypeinfoBattleFloorNode = 0x10241f4c0;
static constexpr uintptr_t kSSPlayerMapFind         = 0x100d0fc78;
static constexpr uintptr_t kDefaultMgrCurStateKey   = 0x100b90c30;
static constexpr uintptr_t kDefaultMgrInstPtr       = 0x1027fc5f0;
static constexpr uintptr_t kDefaultMgrGetState      = 0x101316ba8;
static constexpr uintptr_t kPvpCreateMainPhase      = 0x100e730c4;
static constexpr uintptr_t kVtResultMainPhase       = 0x1024b9be8;
static constexpr uintptr_t kPvpStateSwitch          = 0x100a50990;
static constexpr uintptr_t kDismissInputUi          = 0x100afb354;
static constexpr uintptr_t kFieldAddTurnAction      = 0x100b07b34;

// Non-virtual __DATA slots & __TEXT cave+16 trampolines (injected by build_ios_ipa.py --rt-pvp-test)
static constexpr uintptr_t kSlotSetupRivalData      = 0x102a62800;
static constexpr uintptr_t kOrigSetupRivalData      = 0x102340530;
static constexpr uintptr_t kSlotSetupListUpdate     = 0x102a62808;
static constexpr uintptr_t kOrigSetupListUpdate     = 0x102340548;
static constexpr uintptr_t kSlotPickerOnStart       = 0x102a62810;
static constexpr uintptr_t kOrigPickerOnStart       = 0x102340560;
static constexpr uintptr_t kSlotPickerBattleStart   = 0x102a62818;
static constexpr uintptr_t kOrigPickerBattleStart   = 0x102340578;
static constexpr uintptr_t kSlotRandomLoad          = 0x102a62820;
static constexpr uintptr_t kOrigRandomLoad          = 0x102340590;
static constexpr uintptr_t kSlotUpdateEnemyMaxAct   = 0x102a62828;
static constexpr uintptr_t kOrigUpdateEnemyMaxAct   = 0x1023405a8;
static constexpr uintptr_t kSlotCreateAIAction      = 0x102a62830;
static constexpr uintptr_t kOrigCreateAIAction      = 0x1023405c0;
static constexpr uintptr_t kSlotGetRemainingTime    = 0x102a62838;
static constexpr uintptr_t kOrigGetRemainingTime    = 0x1023405d8;
static constexpr uintptr_t kBattleConfigGetInst     = 0x1006f1d48;
static constexpr uintptr_t kBattleConfigGetEntry    = 0x1008a8e7c;
static constexpr uintptr_t kSlotGotoBattle          = 0x102a62840;
static constexpr uintptr_t kOrigGotoBattle          = 0x1023405f0;
static constexpr uintptr_t kSlotConvertToBattle     = 0x102a62848;
static constexpr uintptr_t kOrigConvertToBattle     = 0x102340608;
static constexpr uintptr_t kSlotUpdateFirstSide     = 0x102a62850;
static constexpr uintptr_t kOrigUpdateFirstSide     = 0x102340620;
static constexpr uintptr_t kSlotActionEndChangePhase= 0x102a62858;
static constexpr uintptr_t kOrigActionEndChangePhase= 0x102340638;
}  // namespace yds_va

// Forward declarations for HUD UI
static void RtShowSimpleAlert(NSString *title, NSString *msg);
@interface JumputiRtPvpHud : NSObject
+ (void)installIfNeeded;
+ (void)installInWindow:(UIWindow *)win;
+ (void)setTopButtonVisible:(BOOL)visible;
+ (void)refreshTimerPill;
+ (void)openLobbyBrowserFromNative;
+ (void)showCreateLobbyDialog;
+ (void)showServerUrlDialog;
+ (void)showEnterCodeDialog;
+ (void)joinLobbyWithCode:(NSString *)code hostPlayerId:(int64_t)hostPid;
+ (void)refreshLobbyBrowserSyncAndUpdate;
+ (void)showReadyWaitOverlay;
+ (void)hideReadyWaitOverlay;
+ (void)notifyBattleTurnReady:(int32_t)turnNumber;
+ (void)sendActionsBatchAsync:(NSString *)jsonBody;
+ (void)sendBattleResultAsync:(BOOL)forfeit winnerId:(int64_t)winnerId;
+ (void)sendDiagAsync:(NSString *)msg;
+ (void)cancelLobbyAsync:(NSString *)roomCode playerId:(int64_t)pid thenRefresh:(BOOL)doRefresh;
+ (void)startPollThreadIfNeeded;
@end

// =========================================================================
// Low-level YDS / Cocos Helpers
// =========================================================================
static void RtPatchVtableSlot(uintptr_t vt_va, size_t byte_off, void *new_fn, void **out_orig) {
    uintptr_t *slot = (uintptr_t *)(vt_va + g_rt_slide + byte_off);
    if (out_orig) *out_orig = (void *)(*slot);
    *slot = (uintptr_t)new_fn;
}

static void RtWriteDataSlot(uintptr_t data_va, void *new_fn) {
    uintptr_t *slot = (uintptr_t *)(data_va + g_rt_slide);
    *slot = (uintptr_t)new_fn;
}

static void *RtGetPVPNode(void) {
    void **pf = (void **)(yds_va::kGlobalBattleFieldPtr + g_rt_slide);
    void *field = *pf;
    return field ? *(void **)((uint8_t *)field + 0xa8) : nullptr;
}

static int32_t RtGetParamInt(void *param_map, const char *key, int32_t def_val) {
    if (!param_map || !key) return def_val;
    auto fn_get = (void *(*)(void *, const char *))(yds_va::kParamGet + g_rt_slide);
    auto fn_int = (int32_t (*)(void *))(yds_va::kParamGetInt + g_rt_slide);
    void *entry = fn_get(param_map, key);
    return entry ? fn_int(entry) : def_val;
}

static void RtSetParamInt(void *param_map, const char *key, int32_t val) {
    if (!param_map || !key) return;
    auto fn_get = (void *(*)(void *, const char *))(yds_va::kParamGet + g_rt_slide);
    auto fn_xor = (uint32_t *(*)())(yds_va::kParamXorKeyFn + g_rt_slide);
    void *entry = fn_get(param_map, key);
    if (!entry) return;
    uint32_t mask = *fn_xor();
    *(uint8_t *)((uint8_t *)entry + 0x4c) = 1;
    *(int32_t *)((uint8_t *)entry + 0x48) = val;
    *(uint32_t *)((uint8_t *)entry + 0x50) = mask ^ (uint32_t)val ^ 0x57763u;
}

static void RtSeedAllRandomGenerators(void) {
    uint32_t seed = 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (!rt_pvp::g_state.active || rt_pvp::g_state.rng_seed == 0) return;
        seed = rt_pvp::g_state.rng_seed;
    }
    auto fn_inst = (void *(*)(int))(yds_va::kRandomGenGetInstance + g_rt_slide);
    auto fn_init = (void (*)(void *, uint32_t, uint32_t))(yds_va::kRandomGenInitialize + g_rt_slide);
    for (int i = 0; i <= 5; ++i) {
        void *rg = fn_inst(i);
        if (rg) fn_init(rg, seed, 0);
    }
    JLog(@"RT_PVP seeded RandomGenerator[0..5] with seed=%u", seed);
}

static void RtLockFirstSideInPVPNode(bool also_set_current = false) {
    int32_t desired = 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (!rt_pvp::g_state.active) return;
        desired = rt_pvp::g_state.first_side;
    }
    void *pvp_node = RtGetPVPNode();
    if (!pvp_node) return;
    void *pm = *(void **)((uint8_t *)pvp_node + 0x28);
    if (!pm) return;
    RtSetParamInt(pm, "first_side", desired);
    if (also_set_current) {
        RtSetParamInt(pm, "current_side", desired);
    }
}

static void *RtFindSSNode(void *root_node, const char *name) {
    if (!root_node || !name) return nullptr;
    auto fn_find = (void *(*)(void *, const std::string &, bool))(yds_va::kSSNodeFind + g_rt_slide);
    std::string s(name);
    return fn_find(root_node, s, true);
}

static void RtSetSSLabelText(void *root_node, const char *name, const char *text) {
    if (!root_node || !name) return;
    // Use kSSNodeFind + __dynamic_cast instead of kSSLabelFind (which calls __assert_rtn on non-labels)
    void *ss_node = RtFindSSNode(root_node, name);
    if (!ss_node) return;
    auto fn_dyncast = (void *(*)(void *, void *, void *, ptrdiff_t))(yds_va::kDynamicCast + g_rt_slide);
    void *ss_lbl = fn_dyncast(ss_node,
                              (void *)(yds_va::kTypeinfoSSNode + g_rt_slide),
                              (void *)(yds_va::kTypeinfoSSLabel + g_rt_slide),
                              0);
    if (!ss_lbl) return;
    *(uint8_t *)((uint8_t *)ss_lbl + 0x88) = 1;
    void **vt = *(void ***)ss_lbl;
    if (!vt || !vt[0xf8 / 8]) return;
    void *cc_lbl = ((void *(*)(void *))vt[0xf8 / 8])(ss_lbl);
    if (!cc_lbl) return;
    auto fn_set_str = (void (*)(void *, const std::string &))(yds_va::kLabelSetString + g_rt_slide);
    std::string val(text ? text : "");
    fn_set_str(cc_lbl, val);
}

static void RtSetSSPartVisible(void *ss_node, void *cocos_node, bool vis, bool scale_hide) {
    if (ss_node) {
        *(uint8_t *)((uint8_t *)ss_node + 0x88) = vis ? 1 : 0;
        void **svt = *(void ***)ss_node;
        if (svt && svt[0xd0 / 8]) {
            ((void (*)(void *, bool, bool))svt[0xd0 / 8])(ss_node, vis, true);
        }
    }
    if (cocos_node) {
        void **cvt = *(void ***)cocos_node;
        ((void (*)(void *, bool))cvt[0x170 / 8])(cocos_node, vis);
        if (scale_hide) {
            float sc = vis ? 1.0f : 0.0f;
            ((void (*)(void *, float, float))cvt[0x090 / 8])(cocos_node, sc, sc);
        }
    }
}

static void RtHideSSNamedPart(void *root_node, const char *name) {
    if (!root_node || !name) return;
    void *ss_node = RtFindSSNode(root_node, name);
    if (!ss_node) return;
    void **svt = *(void ***)ss_node;
    void *cc_node = (svt && svt[0xf0 / 8]) ? ((void *(*)(void *))svt[0xf0 / 8])(ss_node) : *(void **)((uint8_t *)ss_node + 0x28);
    RtSetSSPartVisible(ss_node, cc_node, false, true);
}

static std::string RtFormatCommaInt(int32_t v) {
    std::string s = std::to_string(v < 0 ? 0 : v);
    int n = (int)s.size();
    for (int p = n - 3; p > 0; p -= 3) {
        s.insert((size_t)p, ",");
    }
    return s;
}

static void *RtCreateCCBIButton(const char *ccbi_path, const char *label_text, const char *btn_name, void *touch_delegate, float scale) {
    if (!ccbi_path || !touch_delegate) return nullptr;
    auto fn_init_ctx = (void (*)())(yds_va::kCCBInitSingleton + g_rt_slide);
    auto fn_load_ccb = (void *(*)(void *, const char *))(yds_va::kCCBLoadFile + g_rt_slide);
    fn_init_ctx();
    void *layer = fn_load_ccb((void *)(yds_va::kCCBCtxString + g_rt_slide), ccbi_path);
    if (!layer) return nullptr;

    void *dir = ((void *(*)())(yds_va::kDirectorGetInstance + g_rt_slide))();
    if (dir) {
        struct Sz { float w; float h; };
        Sz *win = (Sz *)((uint8_t *)dir + 0x190);
        void **lvt = *(void ***)layer;
        ((void (*)(void *, void *))lvt[0x160 / 8])(layer, win);
    }

    auto get_child = [&](const char *nm) -> void * {
        void **lvt = *(void ***)layer;
        std::string s(nm);
        return ((void *(*)(void *, const std::string &))lvt[0x6b8 / 8])(layer, s);
    };

    void *lbl = get_child("txt_title");
    if (lbl) {
        void **lvt = *(void ***)lbl;
        std::string txt(label_text ? label_text : "");
        ((void (*)(void *, const std::string &))lvt[0x580 / 8])(lbl, txt);
        ((void (*)(void *, int, bool, bool))(yds_va::kFontSetColor + g_rt_slide))(lbl, 7, true, true);
    }

    void *bt = get_child("bt_ok");
    if (bt) {
        void **bvt = *(void ***)bt;
        std::string bn(btn_name ? btn_name : "rtBtn");
        ((void (*)(void *, const std::string &))bvt[0x2d0 / 8])(bt, bn);
        uint8_t *tc = (uint8_t *)bt + 0x2a8;
        void **tcvt = *(void ***)tc;
        if (tcvt && tcvt[0x110 / 8]) {
            ((void (*)(void *, void *))tcvt[0x110 / 8])(tc, touch_delegate);
        }
    }

    void **rvt = *(void ***)layer;
    ((void (*)(void *, float, float))rvt[0x090 / 8])(layer, scale, scale);
    return layer;
}

static bool RtIsTransitioning(void) {
    void **pt = (void **)(yds_va::kDefaultTransInstPtr + g_rt_slide);
    void *inst = *pt;
    if (!inst) return false;
    void *s1 = *(void **)((uint8_t *)inst + 0x338);
    void *s2 = *(void **)((uint8_t *)inst + 0x340);
    return s1 != nullptr || s2 != nullptr;
}

static void RtPushScene(void *scene_node) {
    if (!scene_node) return;
    struct EmptyFn { uint64_t f[6]; } f1{}, f2{};
    auto fn_push = (void (*)(void *, bool, void *, void *))(yds_va::kDefaultTransPushTo + g_rt_slide);
    fn_push(scene_node, true, &f1, &f2);
}

static void RtPopScene(void) {
    if (RtIsTransitioning()) return;
    struct EmptyFn { uint64_t f[6]; } f{};
    auto fn_pop = (void (*)(bool, void *))(yds_va::kDefaultTransPop + g_rt_slide);
    fn_pop(true, &f);
}

static void RtSetSelectedLobbyRival(void *model) {
    if (g_selected_lobby_rival == model) return;
    auto fn_ret = (void (*)(void *))(yds_va::kRefRetain + g_rt_slide);
    auto fn_rel = (void (*)(void *))(yds_va::kRefRelease + g_rt_slide);
    if (model) fn_ret(model);
    void *old = g_selected_lobby_rival;
    g_selected_lobby_rival = model;
    if (old) fn_rel(old);
}

static int RtCountTeamNonNullUnits(void *rival_model) {
    if (!rival_model) return 0;
    void *team = *(void **)((uint8_t *)rival_model + 0xe8);
    if (!team) return 0;
    void **mb = *(void ***)((uint8_t *)team + 0x70);
    void **me = *(void ***)((uint8_t *)team + 0x78);
    if (!mb || me <= mb || (size_t)(me - mb) > 8) return 0;
    int count = 0;
    for (void **it = mb; it < me; ++it) {
        void *pmem = *it;
        if (pmem && *(void **)((uint8_t *)pmem + 0x60) != nullptr) {
            ++count;
        }
    }
    return count;
}

static int RtTrimNullTeamMembers(void *rival_model) {
    if (!rival_model) return 0;
    void *team = *(void **)((uint8_t *)rival_model + 0xe8);
    if (!team) return 0;
    void **mb = *(void ***)((uint8_t *)team + 0x70);
    void **me = *(void ***)((uint8_t *)team + 0x78);
    if (!mb || me <= mb || (size_t)(me - mb) > 8) return 0;
    auto fn_rel = (void (*)(void *))(yds_va::kRefRelease + g_rt_slide);
    void **dst = mb;
    for (void **it = mb; it < me; ++it) {
        void *pmem = *it;
        if (pmem && *(void **)((uint8_t *)pmem + 0x60) != nullptr) {
            *dst++ = pmem;
        } else if (pmem) {
            fn_rel(pmem);
        }
    }
    *(void ***)((uint8_t *)team + 0x78) = dst;
    return (int)(dst - mb);
}

static int64_t RtGetLocalPlayerId(void) {
    // Prefer the authenticated session player_id parsed from /auth/login (e.g. 100000003/100000004).
    // Note: PlayerModel+0x118 was rank (e.g. 100) and PlayerModel+0x50 may hold an older cached device ID.
    if (gLocalPlayerId >= 100000000LL && gLocalPlayerId < 1900000000LL) {
        return gLocalPlayerId;
    }
    int64_t saved = [[NSUserDefaults standardUserDefaults] integerForKey:@"JumputiRtLastPid"];
    if (saved >= 100000000LL && saved < 1900000000LL) {
        gLocalPlayerId = saved;
        return saved;
    }
    if (saved != 0) {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"JumputiRtLastPid"];
    }
    void *pm = ((void *(*)())(yds_va::kPlayerModelGetInstance + g_rt_slide))();
    if (pm) {
        int64_t pm_pid = *(int64_t *)((uint8_t *)pm + yds_va::kPlayerModelIdOff);
        if (pm_pid >= 100000000LL && pm_pid < 1900000000LL) {
            gLocalPlayerId = pm_pid;
            return pm_pid;
        }
    }
    return 0;
}

static std::string RtGetLocalPlayerName(void) {
    if (!gLocalPlayerName.empty()) return gLocalPlayerName;
    void *pm = ((void *(*)())(yds_va::kPlayerModelGetInstance + g_rt_slide))();
    if (pm) {
        std::string *pname = (std::string *)((uint8_t *)pm + yds_va::kPlayerModelNameOff);
        if (pname && !pname->empty()) return *pname;
    }
    return "Player";
}

// =========================================================================
// Build YDS ValueMap -> PvPSelectRivalModel* from LobbyCardEntry
// =========================================================================
struct YdsRawVec { void **b; void **e; void **c; };

static void RtReleaseYdsModelVec(YdsRawVec *v) {
    if (!v) return;
    auto fn_rel = (void (*)(void *))(yds_va::kRefRelease + g_rt_slide);
    auto fn_del = (void (*)(void *))(yds_va::kOperatorDelete + g_rt_slide);
    if (v->b) {
        for (void **it = v->b; it < v->e; ++it) {
            if (*it) fn_rel(*it);
        }
        fn_del(v->b);
    }
    v->b = v->e = v->c = nullptr;
}

static void RtPopulateYdsValueMapFromDict(uint8_t *vmap_buf, NSDictionary *dict);

static void RtSetValueMapInt(uint8_t *vmap_buf, const char *key, int32_t v) {
    auto fn_idx = (void *(*)(void *, const std::string &))(yds_va::kValueMapIndex + g_rt_slide);
    auto fn_val_i = (void (*)(void *, int32_t))(yds_va::kValueFromInt + g_rt_slide);
    auto fn_val_d = (void (*)(void *))(yds_va::kValueDtor + g_rt_slide);
    uint8_t tmp[16]{};
    fn_val_i(tmp, v);
    std::string k(key);
    void *slot = fn_idx(vmap_buf, k);
    fn_val_d(slot);
    memcpy(slot, tmp, 16);
}

static void RtSetValueMapBool(uint8_t *vmap_buf, const char *key, bool v) {
    auto fn_idx = (void *(*)(void *, const std::string &))(yds_va::kValueMapIndex + g_rt_slide);
    auto fn_val_b = (void (*)(void *, bool))(yds_va::kValueFromBool + g_rt_slide);
    auto fn_val_d = (void (*)(void *))(yds_va::kValueDtor + g_rt_slide);
    uint8_t tmp[16]{};
    fn_val_b(tmp, v);
    std::string k(key);
    void *slot = fn_idx(vmap_buf, k);
    fn_val_d(slot);
    memcpy(slot, tmp, 16);
}

static void RtSetValueMapStr(uint8_t *vmap_buf, const char *key, const std::string &v) {
    auto fn_idx = (void *(*)(void *, const std::string &))(yds_va::kValueMapIndex + g_rt_slide);
    auto fn_val_s = (void (*)(void *, const std::string &))(yds_va::kValueFromStr + g_rt_slide);
    auto fn_val_d = (void (*)(void *))(yds_va::kValueDtor + g_rt_slide);
    uint8_t tmp[16]{};
    fn_val_s(tmp, v);
    std::string k(key);
    void *slot = fn_idx(vmap_buf, k);
    fn_val_d(slot);
    memcpy(slot, tmp, 16);
}

static void RtInitValueMapBuf(uint8_t *vmap_buf) {
    memset(vmap_buf, 0, 48);
    uint32_t one_f = 0x3f800000u; // max_load_factor = 1.0f at +0x20 of libc++ std::unordered_map
    memcpy(vmap_buf + 0x20, &one_f, 4);
}

static void *RtCreateRivalModelFromLobbyDictOnMain(NSDictionary *d) {
    if (![d isKindOfClass:[NSDictionary class]]) return nullptr;
    alignas(8) uint8_t vmap[48];
    RtInitValueMapBuf(vmap);
    int64_t pid = [d[@"player_id"] longLongValue];
    NSString *pname = [d[@"player_name"] isKindOfClass:[NSString class]] ? d[@"player_name"] : @"Player";
    int32_t rank = [d[@"player_rank"] intValue] ?: 1;
    int32_t cur_pt = [d[@"current_point"] intValue];
    int32_t emb = [d[@"emblem_id"] intValue] ?: 1001;
    int32_t temb = [d[@"tower_emblem_id"] intValue];
    BOOL is_temb = [d[@"is_tower_emblem"] boolValue];
    NSString *icon = [d[@"icon_filename"] isKindOfClass:[NSString class]] ? d[@"icon_filename"] : @"";

    RtSetValueMapInt(vmap, "player_id", (int32_t)pid);
    RtSetValueMapInt(vmap, "opponent_id", (int32_t)pid);
    RtSetValueMapStr(vmap, "player_name", pname.UTF8String);
    RtSetValueMapInt(vmap, "player_rank", rank);
    RtSetValueMapInt(vmap, "current_point", cur_pt);
    RtSetValueMapInt(vmap, "emblem_id", emb);
    RtSetValueMapInt(vmap, "tower_emblem_id", temb);
    RtSetValueMapBool(vmap, "is_tower_emblem", is_temb == YES);
    RtSetValueMapStr(vmap, "icon_filename", icon.UTF8String);
    RtSetValueMapBool(vmap, "is_boss", false);

    id fac = d[@"facilities"];
    if ([fac isKindOfClass:[NSArray class]] || [fac isKindOfClass:[NSDictionary class]]) {
        RtPopulateYdsValueMapFromDict(vmap, @{ @"facilities": fac });
    }
    NSDictionary *pinfo = d[@"party_info"];
    NSMutableDictionary *safeParty = [pinfo isKindOfClass:[NSDictionary class]] ? [pinfo mutableCopy] : [NSMutableDictionary dictionary];
    NSArray *rawUnits = [safeParty[@"units"] isKindOfClass:[NSArray class]] ? safeParty[@"units"] : @[];
    NSMutableArray *safeUnits = [NSMutableArray arrayWithCapacity:rawUnits.count];
    for (id u in rawUnits) {
        if (![u isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *ud = (NSDictionary *)u;
        if (![ud[@"main_unit"] isKindOfClass:[NSDictionary class]]) continue;
        NSMutableDictionary *mu = [ud mutableCopy];
        if (![mu[@"support_units"] isKindOfClass:[NSArray class]]) mu[@"support_units"] = @[];
        [safeUnits addObject:mu];
    }
    safeParty[@"units"] = safeUnits;
    RtPopulateYdsValueMapFromDict(vmap, @{ @"party_info": safeParty });

    auto fn_create = (void *(*)(void *))(yds_va::kRivalModelCreateFromMap + g_rt_slide);
    auto fn_dtor_map = (void (*)(void *))(yds_va::kValueMapDtor + g_rt_slide);
    void *model = fn_create(vmap);
    fn_dtor_map(vmap);
    if (model) {
        ((void (*)(void *))(yds_va::kRefRetain + g_rt_slide))(model);
        // Apply Break-Through HP/ATK/Heal bonuses onto hydrated side=1 rival units
        // (matching stock Tower PvP and PlayerStatusKeeper::parseUnits on side=0).
        void *arr[1] = { model };
        YdsRawVec rvec{ &arr[0], &arr[1], &arr[1] };
        ((void (*)(const YdsRawVec *))(yds_va::kUnitBTUpdatePvpRivals + g_rt_slide))(&rvec);
        int nonNull = RtCountTeamNonNullUnits(model);
        JLog(@"RT_PVP createRivalModel pid=%lld in_units=%lu built_units=%d bt=1 model=%p",
             pid, (unsigned long)safeUnits.count, nonNull, model);
    }
    return model;
}

static void *RtCreateRivalModelFromLobbyDict(NSDictionary *d) {
    if (![d isKindOfClass:[NSDictionary class]]) return nullptr;
    if (NSThread.isMainThread) return RtCreateRivalModelFromLobbyDictOnMain(d);
    __block void *res = nullptr;
    dispatch_sync(dispatch_get_main_queue(), ^{
        res = RtCreateRivalModelFromLobbyDictOnMain(d);
    });
    return res;
}

static void RtObjToYdsValue(id obj, uint8_t *dst_slot) {
    auto fn_val_i = (void (*)(void *, int32_t))(yds_va::kValueFromInt + g_rt_slide);
    auto fn_val_b = (void (*)(void *, bool))(yds_va::kValueFromBool + g_rt_slide);
    auto fn_val_s = (void (*)(void *, const std::string &))(yds_va::kValueFromStr + g_rt_slide);
    auto fn_val_v = (void (*)(void *, void *))(yds_va::kValueFromVec + g_rt_slide);
    auto fn_val_m = (void (*)(void *, void *))(yds_va::kValueFromMap + g_rt_slide);
    auto fn_val_d = (void (*)(void *))(yds_va::kValueDtor + g_rt_slide);
    auto fn_dtor_map = (void (*)(void *))(yds_va::kValueMapDtor + g_rt_slide);
    auto fn_vec_push = (void (*)(void *, void *))(yds_va::kValueVecPush + g_rt_slide);
    auto fn_vec_dtor = (void (*)(void *))(yds_va::kValueVecDtor + g_rt_slide);

    fn_val_d(dst_slot);
    memset(dst_slot, 0, 16);

    if ([obj isKindOfClass:[NSNumber class]]) {
        NSNumber *num = (NSNumber *)obj;
        if (CFGetTypeID((__bridge CFTypeRef)num) == CFBooleanGetTypeID()) {
            fn_val_b(dst_slot, [num boolValue]);
        } else {
            fn_val_i(dst_slot, [num intValue]);
        }
    } else if ([obj isKindOfClass:[NSString class]]) {
        std::string s([(NSString *)obj UTF8String] ?: "");
        fn_val_s(dst_slot, s);
    } else if ([obj isKindOfClass:[NSDictionary class]]) {
        alignas(8) uint8_t sub_map[48];
        RtInitValueMapBuf(sub_map);
        RtPopulateYdsValueMapFromDict(sub_map, (NSDictionary *)obj);
        fn_val_m(dst_slot, sub_map);
        fn_dtor_map(sub_map);
    } else if ([obj isKindOfClass:[NSArray class]]) {
        alignas(8) uint8_t sub_vec[24]{};
        for (id elem in (NSArray *)obj) {
            alignas(8) uint8_t elem_val[16]{};
            RtObjToYdsValue(elem, elem_val);
            fn_vec_push(sub_vec, elem_val);
            fn_val_d(elem_val);
        }
        fn_val_v(dst_slot, sub_vec);
        fn_vec_dtor(sub_vec);
    }
}

static void RtPopulateYdsValueMapFromDict(uint8_t *vmap_buf, NSDictionary *dict) {
    if (!vmap_buf || ![dict isKindOfClass:[NSDictionary class]]) return;
    auto fn_idx = (void *(*)(void *, const std::string &))(yds_va::kValueMapIndex + g_rt_slide);
    for (id key in dict) {
        if (![key isKindOfClass:[NSString class]]) continue;
        std::string ks([(NSString *)key UTF8String] ?: "");
        void *slot = fn_idx(vmap_buf, ks);
        RtObjToYdsValue(dict[key], (uint8_t *)slot);
    }
}

static LobbyCardEntry RtParseLobbyCard(NSDictionary *d) {
    LobbyCardEntry e;
    if (![d isKindOfClass:[NSDictionary class]]) return e;
    if ([d[@"room_code"] isKindOfClass:[NSString class]]) e.room_code = [d[@"room_code"] UTF8String];
    if ([d[@"visibility"] isKindOfClass:[NSString class]]) e.visibility = [d[@"visibility"] UTF8String];
    e.player_id = [d[@"player_id"] longLongValue];
    if ([d[@"player_name"] isKindOfClass:[NSString class]]) e.player_name = [d[@"player_name"] UTF8String];
    e.player_rank = [d[@"player_rank"] intValue] ?: 1;
    e.current_point = [d[@"current_point"] intValue];
    e.power = [d[@"power"] intValue];
    e.emblem_id = [d[@"emblem_id"] intValue] ?: 1001;
    e.tower_emblem_id = [d[@"tower_emblem_id"] intValue];
    e.is_tower_emblem = [d[@"is_tower_emblem"] boolValue];
    if ([d[@"icon_filename"] isKindOfClass:[NSString class]]) e.icon_filename = [d[@"icon_filename"] UTF8String];
    e.is_self = [d[@"is_self"] boolValue];
    NSDictionary *rts = d[@"rt_stats"];
    if ([rts isKindOfClass:[NSDictionary class]]) {
        e.wins = [rts[@"wins"] intValue];
        e.losses = [rts[@"losses"] intValue];
        e.streak = [rts[@"streak"] intValue];
    }
    if (d[@"party_info"]) {
        NSData *jd = [NSJSONSerialization dataWithJSONObject:d[@"party_info"] options:0 error:nil];
        if (jd.length > 0) {
            e.party_info_json.assign((const char *)jd.bytes, jd.length);
        }
    }
    return e;
}

// =========================================================================
// UI & Lobby Hook Originals & Replacements
// =========================================================================
using FnViewDtor           = void (*)(void *);
using FnTopInit            = bool (*)(void *);
using FnTopActivated       = void (*)(void *, bool);
using FnTopDeactivated     = void (*)(void *, bool);
using FnTopTouch           = void (*)(void *, void *, void *);
using FnTopSuccessInquire  = void (*)(void *);

using FnRivalInit          = bool (*)(void *);
using FnRivalSetupView     = void (*)(void *);
using FnRivalExit650       = void (*)(void *, uint32_t);
using FnRivalActivated     = void (*)(void *, bool);
using FnRivalDeactivated   = void (*)(void *, bool);
using FnRivalTouch         = void (*)(void *, void *, void *);
using FnRivalSetupData     = void (*)(void *);
using FnRivalSetupListUpd  = void (*)(void *);

using FnPickerOnStart      = void (*)(void *, void *, void *, void *, void *);
using FnPickerBattleStart  = void (*)(void *, void *, void *);
using FnGotoBattle         = void (*)(void *, void *, void *);

static FnViewDtor          g_orig_top_dtor = nullptr;
static FnViewDtor          g_orig_top_del_dtor = nullptr;
static FnTopInit           g_orig_top_init = nullptr;
static FnTopActivated      g_orig_top_activated = nullptr;
static FnTopDeactivated    g_orig_top_deactivated = nullptr;
static FnTopTouch          g_orig_top_touch = nullptr;
static FnTopTouch          g_orig_top_touch_318 = nullptr;
static FnTopSuccessInquire g_orig_top_success = nullptr;

static FnViewDtor          g_orig_rival_dtor = nullptr;
static FnViewDtor          g_orig_rival_del_dtor = nullptr;
static FnRivalInit         g_orig_rival_init = nullptr;
static FnRivalSetupView    g_orig_rival_setup_view = nullptr;
static FnRivalExit650      g_orig_rival_exit_650 = nullptr;
static FnRivalActivated    g_orig_rival_activated = nullptr;
static FnRivalDeactivated  g_orig_rival_deactivated = nullptr;
static FnRivalTouch        g_orig_rival_touch = nullptr;
static FnRivalTouch        g_orig_rival_touch_310 = nullptr;
static FnRivalSetupData    g_orig_setup_rival_data = nullptr;
static FnRivalSetupListUpd g_orig_setup_list_upd = nullptr;

static FnPickerOnStart     g_orig_picker_on_start = nullptr;
static FnPickerBattleStart g_orig_picker_battle_start = nullptr;
static FnRivalTouch        g_orig_picker_touch = nullptr;
static FnRivalTouch        g_orig_picker_touch_320 = nullptr;
static FnGotoBattle        g_orig_goto_battle = nullptr;

static void RtResetLobbyBrowserState(void) {
    g_rt_lobby_browser_mode = false;
    g_active_rival_view = nullptr;
    g_rt_lobby_page = 0;
    g_rt_prev_page_node = nullptr;
    g_rt_next_page_node = nullptr;
}

static void RtDismissPickerPreparingOverlay(void *picker) {
    if (!picker) return;
    void *prep = *(void **)((uint8_t *)picker + 0x358);
    if (prep && *(void ***)prep) {
        void **pvt = *(void ***)prep;
        if (pvt[0x668 / 8]) {
            ((void (*)(void *))pvt[0x668 / 8])(prep);
        }
        *(void **)((uint8_t *)picker + 0x358) = nullptr;
    }
}

static void RtRebuildRivalModelsOnView(void *rival_view);

static void RtPruneRoomFromLobbyCacheOnMain(const std::string &roomCode) {
    if (roomCode.empty()) return;
    std::vector<LobbyCardEntry> removed;
    bool erased = false;
    {
        std::lock_guard<std::mutex> lk(g_lobbies_mu);
        for (auto it = g_rt_lobbies.begin(); it != g_rt_lobbies.end();) {
            if (it->room_code == roomCode) {
                removed.push_back(*it);
                it = g_rt_lobbies.erase(it);
                erased = true;
            } else {
                ++it;
            }
        }
    }
    if (erased && g_active_rival_view && g_rt_lobby_browser_mode && NSThread.isMainThread) {
        RtRebuildRivalModelsOnView(g_active_rival_view);
    }
    if (!removed.empty()) {
        auto fn_rel = (void (*)(void *))(yds_va::kRefRelease + g_rt_slide);
        for (auto &oe : removed) {
            if (oe.rival_model) fn_rel(oe.rival_model);
        }
    }
}

static void RtClearMatchKeepBrowser(void) {
    std::string ended_room;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        ended_room = rt_pvp::g_state.room_code;
        rt_pvp::g_state.reset_locked();
    }
    g_rt_picker_ready_confirmed = false;
    g_picker_from_battle_start = false;
    g_picker_pending_x1 = nullptr;
    g_picker_pending_x2 = nullptr;
    if (g_picker_pending_touch) {
        ((void (*)(void *))(yds_va::kRefRelease + g_rt_slide))(g_picker_pending_touch);
        g_picker_pending_touch = nullptr;
    }
    if (g_picker_pending_evt) {
        ((void (*)(void *))(yds_va::kRefRelease + g_rt_slide))(g_picker_pending_evt);
        g_picker_pending_evt = nullptr;
    }
    g_active_picker_view = nullptr;
    g_latest_opp_dict = nil;
    g_self_host_lobby_dict = nil;
    RtPruneRoomFromLobbyCacheOnMain(ended_room);
}

static dispatch_queue_t RtLobbyNetQueue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.jumputi.rtpvp.lobbynet", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static std::string RtNodeOrCompName(void *cur) {
    if (!cur) return "";
    void **cvt = *(void ***)cur;
    if (cvt && cvt[0x2c8 / 8]) {
        std::string *nm = ((std::string *(*)(void *))cvt[0x2c8 / 8])(cur);
        if (nm && !nm->empty()) return *nm;
    }
    auto fn_dyncast = (void *(*)(void *, void *, void *, ptrdiff_t))(yds_va::kDynamicCast + g_rt_slide);
    void *comp = fn_dyncast(cur,
                            (void *)(yds_va::kTypeinfoCCNode + g_rt_slide),
                            (void *)(yds_va::kTypeinfoUIInputComp + g_rt_slide),
                            -2);
    if (comp) {
        void **comp_vt = *(void ***)comp;
        if (comp_vt && comp_vt[0x198 / 8]) {
            std::string cname = ((std::string (*)(void *))comp_vt[0x198 / 8])(comp);
            if (!cname.empty()) return cname;
        }
    }
    return "";
}

static std::string RtResolveTouchButtonName(void *node, void **out_btn = nullptr) {
    if (out_btn) *out_btn = nullptr;
    if (!node) return "";
    std::string first_non_empty;
    void *cur = node;
    for (int hop = 0; hop < 6 && cur; ++hop) {
        std::string nm = RtNodeOrCompName(cur);
        if (!nm.empty()) {
            if (first_non_empty.empty()) first_non_empty = nm;
            if (nm == "rtCreateLobbyBtn" || nm == "rtEnterCodeBtn" ||
                nm == "rtPrevPageBtn" || nm == "rtNextPageBtn" ||
                nm == "obj_bt_com_001_035" || nm == "bt_000" ||
                nm == "obj_bt_com_002_014" || nm == "obj_bt_com_001_028" ||
                nm == "img_dummybadge_00" || nm == "bt_001") {
                if (out_btn) *out_btn = cur;
                return nm;
            }
        }
        cur = *(void **)((uint8_t *)cur + 0x190);
    }
    return first_non_empty;
}

static void RtCancelHostedLobbyOnExit(bool refresh) {
    std::string cancel_room;
    int64_t cancel_pid = 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active && rt_pvp::g_state.is_host &&
            !rt_pvp::g_state.in_battle && !rt_pvp::g_state.both_ready &&
            rt_pvp::g_state.opponent_id == 0 && !rt_pvp::g_state.room_code.empty()) {
            cancel_room = rt_pvp::g_state.room_code;
            cancel_pid = rt_pvp::g_state.local_player_id;
            g_rt_local_ended = true;
            g_self_host_lobby_dict = nil;
            rt_pvp::g_state.reset_locked();
        }
    }
    if (!cancel_room.empty()) {
        NSString *rc = [NSString stringWithUTF8String:cancel_room.c_str()];
        [JumputiRtPvpHud hideReadyWaitOverlay];
        [JumputiRtPvpHud refreshTimerPill];
        [JumputiRtPvpHud cancelLobbyAsync:rc playerId:cancel_pid thenRefresh:refresh];
    }
}

static bool RtLaunchTeamPicker(void) {
    uint8_t *train_flag = (uint8_t *)(yds_va::kPvPInfoTrainingByte + g_rt_slide);
    *train_flag = 1;

    void *rival = g_selected_lobby_rival;
    if (!rival) {
        std::lock_guard<std::mutex> lk(g_lobbies_mu);
        for (const auto &e : g_rt_lobbies) {
            if (!e.is_self && e.rival_model) { rival = e.rival_model; break; }
        }
    }
    if (!rival) {
        JLog(@"RT_PVP RtLaunchTeamPicker aborted: no opponent rival_model");
        return false;
    }
    RtSetSelectedLobbyRival(rival);
    int validUnits = RtCountTeamNonNullUnits(rival);
    if (validUnits <= 0) {
        JLog(@"RT_PVP RtLaunchTeamPicker aborted: rival_model=%p has 0 hydrated units!", rival);
        RtShowSimpleAlert(@"RT-PvP", JSTR(@"相手のパーティ情報の取得に失敗しました。\nロビーを更新してもう一度お試しください。", @"Opponent party data was empty.\nPlease refresh lobbies and try again."));
        return false;
    }
    if (validUnits < 4) {
        RtTrimNullTeamMembers(rival);
    }

    auto fn_create_picker = (void *(*)(void *, int))(yds_va::kTeamPickerViewCreate + g_rt_slide);
    *(int32_t *)(0x102a32388 + g_rt_slide) = *(int32_t *)((uint8_t *)rival + 0x5c);

    *(uint8_t *)((uint8_t *)rival + 0xb8) = 1;
    void *picker = fn_create_picker(rival, 0);
    *(uint8_t *)((uint8_t *)rival + 0xb8) = 0;

    if (!picker) {
        JLog(@"RT_PVP PvPTeamPickerView::create returned null");
        return false;
    }
    g_active_picker_view = picker;
    RtPushScene(picker);
    JLog(@"RT_PVP pushed PvPTeamPickerView=%p", picker);
    return true;
}

static void RtPushLobbyBrowserOnMain(void) {
    if (g_active_rival_view && g_rt_lobby_browser_mode) {
        JLog(@"RT_PVP skipping duplicate Lobby Browser push (existing=%p)", g_active_rival_view);
        return;
    }
    void **pv = (void **)((yds_va::kOperatorNew + g_rt_slide));
    auto fn_new = (void *(*)(size_t))pv;
    auto fn_ret = (void (*)(void *))(yds_va::kRefRetain + g_rt_slide);
    auto fn_create_rv = (void *(*)(YdsRawVec *))(yds_va::kSelectRivalViewCreate + g_rt_slide);

    std::vector<void *> models;
    {
        std::lock_guard<std::mutex> lk(g_lobbies_mu);
        for (size_t i = 0; i < g_rt_lobbies.size() && i < 4; ++i) {
            if (g_rt_lobbies[i].rival_model) {
                models.push_back(g_rt_lobbies[i].rival_model);
            }
        }
    }
    if (models.empty()) {
        NSDictionary *dummy = @{
            @"room_code": @"0000", @"player_id": @1, @"player_name": @"No Open Lobbies",
            @"player_rank": @1, @"current_point": @0, @"emblem_id": @1001, @"icon_filename": @""
        };
        void *dm = RtCreateRivalModelFromLobbyDict(dummy);
        if (dm) models.push_back(dm);
    }
    while (models.size() < 4 && !models.empty()) {
        models.push_back(models[0]);
    }
    if (models.empty()) return;

    void **vec_buf = (void **)fn_new(models.size() * sizeof(void *));
    for (size_t i = 0; i < models.size(); ++i) {
        vec_buf[i] = models[i];
        fn_ret(models[i]);
    }
    YdsRawVec vec{ vec_buf, vec_buf + models.size(), vec_buf + models.size() };

    g_rt_lobby_browser_mode = true;
    void *rival_view = fn_create_rv(&vec);
    RtReleaseYdsModelVec(&vec);

    if (rival_view) {
        RtPushScene(rival_view);
        JLog(@"RT_PVP pushed native Lobby Browser PvPSelectRivalView=%p", rival_view);
    } else {
        g_rt_lobby_browser_mode = false;
    }
}

static void RtEnsureRivalTouchable(void *self) {
    if (!self) return;
    void *blocker = *(void **)((uint8_t *)self + 0x4d8);
    if (blocker) {
        void **bvt = *(void ***)blocker;
        if (bvt && bvt[0x170 / 8]) {
            ((void (*)(void *, bool))bvt[0x170 / 8])(blocker, false);
        }
    }
    *(uint8_t *)((uint8_t *)self + 0x4e0) = 1;
    void **ph = (void **)(yds_va::kHeaderViewInstPtr + g_rt_slide);
    void *hdr = ph ? *ph : nullptr;
    if (hdr) {
        *(uint8_t *)((uint8_t *)hdr + 0x3f8) = 1;
    }
}

static void hook_top_dtor(void *self) {
    if (self && self == g_active_pvp_top_view) g_active_pvp_top_view = nullptr;
    if (g_orig_top_dtor) g_orig_top_dtor(self);
}

static void hook_top_del_dtor(void *self) {
    if (self && self == g_active_pvp_top_view) g_active_pvp_top_view = nullptr;
    if (g_orig_top_del_dtor) g_orig_top_del_dtor(self);
}

struct CocosVec2 { float x; float y; };
struct CocosSize { float width; float height; };
struct CocosColor4B { uint8_t r; uint8_t g; uint8_t b; uint8_t a; };

using FnMenuItemActivate = void (*)(void *);
static FnMenuItemActivate g_orig_menu_item_activate = nullptr;

static void hook_menu_item_activate(void *self) {
    if (self) {
        void **vt = *(void ***)self;
        std::string *nm = (vt && vt[0x2c8 / 8]) ? ((std::string *(*)(void *))vt[0x2c8 / 8])(self) : nullptr;
        if (nm) {
            if (*nm == "rtPvpNativeBtn") {
                if (!RtIsTransitioning()) {
                    JLog(@"RT_PVP Duel Top Option A VS button tapped!");
                    dispatch_async(dispatch_get_main_queue(), ^{ [JumputiRtPvpHud openLobbyBrowserFromNative]; });
                }
                return;
            }
            if (*nm == "rtCreateLobbyBtn") {
                if (!RtIsTransitioning()) {
                    JLog(@"RT_PVP Design #06 Create Lobby tapped!");
                    dispatch_async(dispatch_get_main_queue(), ^{ [JumputiRtPvpHud showCreateLobbyDialog]; });
                }
                return;
            }
            if (*nm == "rtEnterCodeBtn") {
                if (!RtIsTransitioning()) {
                    JLog(@"RT_PVP Design #06 Enter Code tapped!");
                    dispatch_async(dispatch_get_main_queue(), ^{ [JumputiRtPvpHud showEnterCodeDialog]; });
                }
                return;
            }
            if (*nm == "rtRefreshLobbyBtn") {
                if (!RtIsTransitioning()) {
                    JLog(@"RT_PVP Design #06 Refresh tapped!");
                    dispatch_async(RtLobbyNetQueue(), ^{ [JumputiRtPvpHud refreshLobbyBrowserSyncAndUpdate]; });
                }
                return;
            }
        }
    }
    if (g_orig_menu_item_activate) g_orig_menu_item_activate(self);
}

static void *RtLoadBundlePngSprite(const char *relPath) {
    if (!relPath) return nullptr;
    NSString *fullPath = [[[NSBundle mainBundle] bundlePath]
        stringByAppendingPathComponent:[NSString stringWithUTF8String:relPath]];
    UIImage *img = [UIImage imageWithContentsOfFile:fullPath];
    if (!img || !img.CGImage) {
        JLog(@"RT_PVP RtLoadBundlePngSprite missing image at %@", fullPath);
        return nullptr;
    }
    CGImageRef cgImg = img.CGImage;
    int w = (int)CGImageGetWidth(cgImg);
    int h = (int)CGImageGetHeight(cgImg);
    if (w <= 0 || h <= 0) return nullptr;
    size_t dataLen = (size_t)w * (size_t)h * 4;
    std::vector<uint8_t> pixels(dataLen, 0);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        pixels.data(), w, h, 8, (size_t)w * 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return nullptr;
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cgImg);
    CGContextRelease(ctx);

    auto fn_new = (void *(*)(size_t))(yds_va::kOperatorNew + g_rt_slide);
    auto fn_tex_ctor = (void (*)(void *))(yds_va::kCCTexture2DCtor + g_rt_slide);
    auto fn_tex_init = (bool (*)(void *, const void *, ssize_t, int, int, int, const CocosSize &))(yds_va::kCCTexture2DInitWithData + g_rt_slide);
    auto fn_sprite_tex = (void *(*)(void *))(yds_va::kCCSpriteCreateWithTex + g_rt_slide);
    auto fn_rel = (void (*)(void *))(yds_va::kRefRelease + g_rt_slide);

    void *tex = fn_new(0x88);
    if (!tex) return nullptr;
    fn_tex_ctor(tex);
    CocosSize csSize{(float)w, (float)h};
    if (!fn_tex_init(tex, pixels.data(), (ssize_t)dataLen, 2, w, h, csSize)) {
        JLog(@"RT_PVP RtLoadBundlePngSprite initWithData failed for %s (%dx%d)", relPath, w, h);
        fn_rel(tex);
        return nullptr;
    }
    void *sprite = fn_sprite_tex(tex);
    fn_rel(tex);
    return sprite;
}

static void *RtBuildDuelOptionAVisual(bool pressed) {
    auto fn_node_create = (void *(*)())(yds_va::kCCNodeCreate + g_rt_slide);
    auto fn_label_ttf = (void *(*)(const std::string &, const std::string &, float, const CocosSize &, int, int))(yds_va::kCCLabelCreateWithTTF + g_rt_slide);

    void *cont = fn_node_create();
    if (!cont) return nullptr;
    const float w = 152.0f, h = 142.0f;
    void **cvt = *(void ***)cont;
    CocosSize sz{w, h};
    CocosVec2 anc{0.5f, 0.5f};
    ((void (*)(void *, const CocosSize &))cvt[0x160 / 8])(cont, sz);
    ((void (*)(void *, const CocosVec2 &))cvt[0x148 / 8])(cont, anc);

    float s = pressed ? 0.94f : 1.0f;
    void *icon = RtLoadBundlePngSprite("rt_pvp_ui/bt_pvp_000.png");
    if (icon) {
        void **ivt = *(void ***)icon;
        ((void (*)(void *, float, float))ivt[0x090 / 8])(icon, 0.62f * s, 0.62f * s);
        ((void (*)(void *, float, float))ivt[0x0c8 / 8])(icon, w * 0.5f, h * 0.5f + 10.0f);
        ((void (*)(void *, void *, int))cvt[0x218 / 8])(cont, icon, 1);
    }

    void *plate = RtLoadBundlePngSprite("rt_pvp_ui/pl_pvp_situ_004.png");
    if (plate) {
        void **pvt = *(void ***)plate;
        ((void (*)(void *, float, float))pvt[0x090 / 8])(plate, 0.63f * s, 0.65f * s);
        ((void (*)(void *, float, float))pvt[0x0c8 / 8])(plate, w * 0.5f, 24.0f);
        ((void (*)(void *, void *, int))cvt[0x218 / 8])(cont, plate, 2);
    }

    std::string lblText(JumputiIsJapaneseMode() ? "リアルタイム" : "Real-Time");
    std::string fontPath("font/MYUENHK-SEMIBOLD.OTF");
    CocosSize zeroSz{0.0f, 0.0f};
    void *lbl = fn_label_ttf(lblText, fontPath, 17.5f, zeroSz, 1, 1);
    if (lbl) {
        void **lvt = *(void ***)lbl;
        CocosColor4B white{255, 255, 255, 255};
        CocosColor4B outline{20, 8, 4, 255};
        ((void (*)(void *, const CocosColor4B &))lvt[0x590 / 8])(lbl, white);
        ((void (*)(void *, const CocosColor4B &, int))lvt[0x5a0 / 8])(lbl, outline, 3);
        ((void (*)(void *, float, float))lvt[0x090 / 8])(lbl, s, s);
        ((void (*)(void *, float, float))lvt[0x0c8 / 8])(lbl, w * 0.5f, 25.0f);
        ((void (*)(void *, void *, int))cvt[0x218 / 8])(cont, lbl, 3);
    }
    return cont;
}

static bool hook_pvp_top_init(void *self) {
    RtResetLobbyBrowserState();
    g_active_pvp_top_view = self;
    bool ok = g_orig_top_init ? g_orig_top_init(self) : true;
    if (!ok || !self) return ok;

    void *ss_player = *(void **)((uint8_t *)self + 0x330);
    void *active_root = nullptr;
    if (ss_player) {
        std::string ss_nm("18_000_dueltop");
        auto fn_find_root = (void *(*)(void *, const std::string &))(yds_va::kSSPlayerMapFind + g_rt_slide);
        void *it = fn_find_root((uint8_t *)ss_player + 0x2e0, ss_nm);
        if (it && it != (uint8_t *)ss_player + 0x2e8) {
            active_root = *(void **)((uint8_t *)it + 0x38);
        }
    }
    void *root_node = active_root ? *(void **)((uint8_t *)active_root + 0x28) : nullptr;
    void *prac_ss = root_node ? RtFindSSNode(root_node, "obj_bt_pvp_006") : nullptr;

    void *dir = ((void *(*)())(yds_va::kDirectorGetInstance + g_rt_slide))();
    float win_w = 640.0f, win_h = 1136.0f;
    if (dir) {
        win_w = *(float *)((uint8_t *)dir + 0x190);
        win_h = *(float *)((uint8_t *)dir + 0x194);
    }
    if (win_w < 200.0f || win_w > 3000.0f) win_w = 640.0f;
    float prac_x = 75.0f;
    float prac_y = win_h > 200.0f ? (win_h * 0.635f) : 720.0f;
    if (prac_ss) {
        float px = *(float *)((uint8_t *)prac_ss + 0x178);
        float py = *(float *)((uint8_t *)prac_ss + 0x17c);
        if (px > 10.0f && px < 250.0f) prac_x = px;
        if (py > 120.0f && py < 2000.0f) prac_y = py + 1.0f;
    }

    float rx = win_w - prac_x;
    void *norm = RtBuildDuelOptionAVisual(false);
    void *sel = RtBuildDuelOptionAVisual(true);
    auto fn_item_create = (void *(*)())(yds_va::kCCMenuItemSpriteCreate + g_rt_slide);
    auto fn_set_norm = (void (*)(void *, void *))(yds_va::kCCMenuItemSetNormalImg + g_rt_slide);
    auto fn_set_sel = (void (*)(void *, void *))(yds_va::kCCMenuItemSetSelImg + g_rt_slide);
    auto fn_menu_create = (void *(*)())(yds_va::kCCMenuCreate + g_rt_slide);

    void *item = (norm && sel) ? fn_item_create() : nullptr;
    if (item) {
        fn_set_norm(item, norm);
        fn_set_sel(item, sel);
        void **ivt = *(void ***)item;
        std::string bname("rtPvpNativeBtn");
        ((void (*)(void *, const std::string &))ivt[0x2d0 / 8])(item, bname);
        ((void (*)(void *, float, float))ivt[0x0c8 / 8])(item, rx, prac_y);
        void *menu = fn_menu_create();
        if (menu) {
            void **mvt = *(void ***)menu;
            ((void (*)(void *, void *, int))mvt[0x210 / 8])(menu, item, 0);
            ((void (*)(void *, float, float))mvt[0x0c8 / 8])(menu, 0.0f, 0.0f);
            void **self_vt = *(void ***)self;
            ((void (*)(void *, void *, int))self_vt[0x218 / 8])(self, menu, 25);
            JLog(@"RT_PVP mounted Duel Option A VS badge at (%.1f, %.1f)", rx, prac_y);
            return ok;
        }
    }

    // Fallback to CCBI if PNG assets were not found
    void *rt_btn = RtCreateCCBIButton("99_parts/p_bt_com_000_002.ccbi",
                                      JumputiIsJapaneseMode() ? "リアルタイム\n対戦" : "Real-Time\nPvP",
                                      "rtPvpNativeBtn",
                                      (uint8_t *)self + 0x318,
                                      0.86f);
    if (rt_btn) {
        void **vt = *(void ***)rt_btn;
        ((void (*)(void *, float, float))vt[0x0c8 / 8])(rt_btn, rx, prac_y);
        void **self_vt = *(void ***)self;
        ((void (*)(void *, void *, int))self_vt[0x218 / 8])(self, rt_btn, 25);
        JLog(@"RT_PVP mounted fallback CCB button at (%.1f, %.1f)", rx, prac_y);
    }
    return ok;
}

static void hook_pvp_top_activated(void *self, bool animated) {
    bool was_browser = g_rt_lobby_browser_mode;
    RtResetLobbyBrowserState();
    if (was_browser) {
        RtCancelHostedLobbyOnExit(false);
    }
    g_active_pvp_top_view = self;
    if (g_orig_top_activated) g_orig_top_activated(self, animated);
    dispatch_async(dispatch_get_main_queue(), ^{ [JumputiRtPvpHud setTopButtonVisible:YES]; });
}

static void hook_pvp_top_deactivated(void *self, bool animated) {
    dispatch_async(dispatch_get_main_queue(), ^{ [JumputiRtPvpHud setTopButtonVisible:NO]; });
    if (g_orig_top_deactivated) g_orig_top_deactivated(self, animated);
}

static bool RtHandlePvPTopNodeTouch(void *node) {
    if (!node || RtIsTransitioning()) return false;
    void **vt = *(void ***)node;
    std::string *nm = ((std::string *(*)(void *))vt[0x2c8 / 8])(node);
    if (nm && *nm == "rtPvpNativeBtn") {
        JLog(@"RT_PVP Duel Top button tapped!");
        dispatch_async(dispatch_get_main_queue(), ^{ [JumputiRtPvpHud openLobbyBrowserFromNative]; });
        return true;
    }
    return false;
}

static void hook_pvp_top_touch(void *self, void *touch, void *node) {
    if (RtHandlePvPTopNodeTouch(node)) return;
    if (g_orig_top_touch) g_orig_top_touch(self, touch, node);
}

static void hook_pvp_top_touch_318(void *subobj, void *touch, void *node) {
    if (RtHandlePvPTopNodeTouch(node)) return;
    if (g_orig_top_touch_318) g_orig_top_touch_318(subobj, touch, node);
}

static void hook_pvp_top_success(void *self) {
    if (g_orig_top_success) g_orig_top_success(self);
    if (g_rt_picker_launch_pending) {
        g_rt_picker_launch_pending = false;
        RtLaunchTeamPicker();
    } else if (g_rt_lobby_auto_open_pending) {
        g_rt_lobby_auto_open_pending = false;
        RtPushLobbyBrowserOnMain();
    }
}

static void hook_rival_dtor(void *self) {
    if (self && self == g_active_rival_view) {
        if (g_rt_lobby_browser_mode) RtCancelHostedLobbyOnExit(false);
        RtResetLobbyBrowserState();
    }
    if (g_orig_rival_dtor) g_orig_rival_dtor(self);
}

static void hook_rival_del_dtor(void *self) {
    if (self && self == g_active_rival_view) {
        if (g_rt_lobby_browser_mode) RtCancelHostedLobbyOnExit(false);
        RtResetLobbyBrowserState();
    }
    if (g_orig_rival_del_dtor) g_orig_rival_del_dtor(self);
}

static void RtSetCocosNodeName(void *node, const char *name) {
    if (!node || !name) return;
    void **vt = *(void ***)node;
    std::string s(name);
    ((void (*)(void *, const std::string &))vt[0x2d0 / 8])(node, s);
}

static void *RtGetCocosChildByName(void *parent, const char *name) {
    if (!parent || !name) return nullptr;
    void **vt = *(void ***)parent;
    std::string s(name);
    return ((void *(*)(void *, const std::string &))vt[0x230 / 8])(parent, s);
}

static void *RtCreateLabelTTF(
        const char *text,
        float fontSize,
        CocosColor4B color,
        CocosColor4B outline,
        int outlinePx) {
    auto fn_label_ttf = (void *(*)(const std::string &, const std::string &, float, const CocosSize &, int, int))(yds_va::kCCLabelCreateWithTTF + g_rt_slide);
    std::string lblText(text ? text : "");
    std::string fontPath("font/MYUENHK-SEMIBOLD.OTF");
    CocosSize zeroSz{0.0f, 0.0f};
    void *lbl = fn_label_ttf(lblText, fontPath, fontSize, zeroSz, 1, 1);
    if (lbl) {
        void **lvt = *(void ***)lbl;
        ((void (*)(void *, const CocosColor4B &))lvt[0x590 / 8])(lbl, color);
        if (outlinePx > 0) {
            ((void (*)(void *, const CocosColor4B &, int))lvt[0x5a0 / 8])(lbl, outline, outlinePx);
        }
    }
    return lbl;
}

static float RtGetSafeAreaBottomCocos(float win_h) {
    __block float safe_ui = 0.0f;
    __block float ui_h = 0.0f;
    void (^read_insets)(void) = ^{
        UIWindow *kw = nil;
        if (@available(iOS 13.0, *)) {
            for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
                if (![sc isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                    if (w.isKeyWindow) { kw = w; break; }
                }
                if (kw) break;
            }
        }
        if (!kw) kw = [UIApplication sharedApplication].keyWindow;
        if (kw) {
            if (@available(iOS 11.0, *)) safe_ui = (float)kw.safeAreaInsets.bottom;
            ui_h = (float)kw.bounds.size.height;
        }
    };
    if ([NSThread isMainThread]) {
        read_insets();
    } else {
        dispatch_sync(dispatch_get_main_queue(), read_insets);
    }
    if (ui_h > 10.0f && safe_ui > 1.0f) {
        float safe_cc = safe_ui * (win_h / ui_h);
        return fmaxf(26.0f, safe_cc * 0.55f + 4.0f);
    }
    return (win_h > 1220.0f) ? 28.0f : 10.0f;
}

static void *RtBuildDockWideBtnVisual(
        float w,
        float h,
        const char *pngPath,
        const char *title,
        const char *subtitle,
        CocosColor4B outline,
        bool pressed) {
    auto fn_node_create = (void *(*)())(yds_va::kCCNodeCreate + g_rt_slide);
    void *cont = fn_node_create();
    if (!cont) return nullptr;
    void **cvt = *(void ***)cont;
    CocosSize sz{w, h};
    CocosVec2 anc{0.5f, 0.5f};
    ((void (*)(void *, const CocosSize &))cvt[0x160 / 8])(cont, sz);
    ((void (*)(void *, const CocosVec2 &))cvt[0x148 / 8])(cont, anc);

    float s = pressed ? 0.95f : 1.0f;
    if (void *bg = RtLoadBundlePngSprite(pngPath)) {
        void **bvt = *(void ***)bg;
        ((void (*)(void *, float, float))bvt[0x090 / 8])(bg, (w / 234.0f) * s, (h / 90.0f) * s);
        ((void (*)(void *, float, float))bvt[0x0c8 / 8])(bg, w * 0.5f, h * 0.5f);
        ((void (*)(void *, void *, int))cvt[0x218 / 8])(cont, bg, 1);
    }
    if (void *l1 = RtCreateLabelTTF(title, 19.5f * s, {255, 255, 255, 255}, outline, 2)) {
        void **lvt = *(void ***)l1;
        ((void (*)(void *, float, float))lvt[0x0c8 / 8])(l1, w * 0.5f, h * 0.64f);
        ((void (*)(void *, void *, int))cvt[0x218 / 8])(cont, l1, 2);
    }
    if (void *l2 = RtCreateLabelTTF(subtitle, 12.0f * s, {255, 232, 175, 255}, outline, 2)) {
        void **lvt = *(void ***)l2;
        ((void (*)(void *, float, float))lvt[0x0c8 / 8])(l2, w * 0.5f, h * 0.29f);
        ((void (*)(void *, void *, int))cvt[0x218 / 8])(cont, l2, 2);
    }
    return cont;
}

static void *RtBuildDockRefreshBtnVisual(float w, float h, bool pressed) {
    auto fn_node_create = (void *(*)())(yds_va::kCCNodeCreate + g_rt_slide);
    void *cont = fn_node_create();
    if (!cont) return nullptr;
    void **cvt = *(void ***)cont;
    CocosSize sz{w, h};
    CocosVec2 anc{0.5f, 0.5f};
    ((void (*)(void *, const CocosSize &))cvt[0x160 / 8])(cont, sz);
    ((void (*)(void *, const CocosVec2 &))cvt[0x148 / 8])(cont, anc);

    float s = pressed ? 0.95f : 1.0f;
    if (void *bg = RtLoadBundlePngSprite("rt_pvp_ui/bt_com_001_014.png")) {
        void **bvt = *(void ***)bg;
        ((void (*)(void *, float, float))bvt[0x090 / 8])(bg, (w / 94.0f) * s, (h / 80.0f) * s);
        ((void (*)(void *, float, float))bvt[0x0c8 / 8])(bg, w * 0.5f, h * 0.5f);
        ((void (*)(void *, void *, int))cvt[0x218 / 8])(cont, bg, 1);
    }
    if (void *ico = RtLoadBundlePngSprite("rt_pvp_ui/bt_com_011_002.png")) {
        void **ivt = *(void ***)ico;
        float isc = (h * 0.62f / 60.0f) * s;
        ((void (*)(void *, float, float))ivt[0x090 / 8])(ico, isc, isc);
        ((void (*)(void *, float, float))ivt[0x0c8 / 8])(ico, w * 0.5f, h * 0.5f);
        ((void (*)(void *, void *, int))cvt[0x218 / 8])(cont, ico, 2);
    }
    return cont;
}

static void RtEnsureNotchlessLobbyFrame(void *root_node, float win_w, float win_h, float dock_top_screen) {
    (void)win_w;
    (void)win_h;
    (void)dock_top_screen;
    if (!root_node) return;
    if (void *pl185_ss = RtFindSSNode(root_node, "pl_com_185")) {
        void **svt = *(void ***)pl185_ss;
        void *pl185_cc = (svt && svt[0xf0 / 8]) ? ((void *(*)(void *))svt[0xf0 / 8])(pl185_ss) : *(void **)((uint8_t *)pl185_ss + 0x28);
        RtSetSSPartVisible(pl185_ss, pl185_cc, false, true);
    }
}

static void RtEnsureDesign06Dock(void *self, void *root_node, size_t open_count) {
    if (!self || !root_node) return;
    void *dir = ((void *(*)())(yds_va::kDirectorGetInstance + g_rt_slide))();
    float win_w = (dir && *(float *)((uint8_t *)dir + 0x190) > 200.0f) ? *(float *)((uint8_t *)dir + 0x190) : 640.0f;
    float win_h = (dir && *(float *)((uint8_t *)dir + 0x194) > 200.0f) ? *(float *)((uint8_t *)dir + 0x194) : 1136.0f;

    if (void *refresh_ss = RtFindSSNode(root_node, "obj_bt_com_001_035")) {
        void **svt = *(void ***)refresh_ss;
        void *refresh_cc = (svt && svt[0xf0 / 8]) ? ((void *(*)(void *))svt[0xf0 / 8])(refresh_ss) : *(void **)((uint8_t *)refresh_ss + 0x28);
        RtSetSSPartVisible(refresh_ss, refresh_cc, false, true);
    }

    float dock_w = (win_w > 630.0f) ? 616.0f : (win_w - 24.0f);
    float dock_h = (win_h > 1220.0f) ? 94.0f : 88.0f;
    float dock_bottom = RtGetSafeAreaBottomCocos(win_h);
    float dock_cy = dock_bottom + dock_h * 0.5f;
    float dock_top = dock_bottom + dock_h;

    RtEnsureNotchlessLobbyFrame(root_node, win_w, win_h, dock_top);

    void *dock = RtGetCocosChildByName(self, "rtLobbyBottomDock");
    if (!dock) {
        auto fn_node_create = (void *(*)())(yds_va::kCCNodeCreate + g_rt_slide);
        dock = fn_node_create();
        if (dock) {
            RtSetCocosNodeName(dock, "rtLobbyBottomDock");
            void **dvt = *(void ***)dock;
            CocosSize dsz{dock_w, dock_h};
            CocosVec2 danc{0.5f, 0.5f};
            ((void (*)(void *, const CocosSize &))dvt[0x160 / 8])(dock, dsz);
            ((void (*)(void *, const CocosVec2 &))dvt[0x148 / 8])(dock, danc);
            ((void (*)(void *, float, float))dvt[0x0c8 / 8])(dock, win_w * 0.5f, dock_cy);

            if (void *dbg = RtLoadBundlePngSprite("rt_pvp_ui/rt_dock_bg.png")) {
                void **bvt = *(void ***)dbg;
                ((void (*)(void *, float, float))bvt[0x090 / 8])(dbg, dock_w / 616.0f, dock_h / 96.0f);
                ((void (*)(void *, float, float))bvt[0x0c8 / 8])(dbg, dock_w * 0.5f, dock_h * 0.5f);
                ((void (*)(void *, void *, int))dvt[0x218 / 8])(dock, dbg, 1);
            }

            float btn_h = dock_h - 20.0f;
            float pad_x = 14.0f;
            float gap_x = 10.0f;
            float inner_w = dock_w - 2.0f * pad_x - 2.0f * gap_x;
            float w_create = inner_w * 0.443f;
            float w_code = inner_w * 0.415f;
            float w_ref = inner_w - w_create - w_code;
            float btn_y = dock_h * 0.5f;

            float cx_create = pad_x + w_create * 0.5f;
            float cx_code = pad_x + w_create + gap_x + w_code * 0.5f;
            float cx_ref = pad_x + w_create + gap_x + w_code + gap_x + w_ref * 0.5f;

            auto fn_item_create = (void *(*)())(yds_va::kCCMenuItemSpriteCreate + g_rt_slide);
            auto fn_set_norm = (void (*)(void *, void *))(yds_va::kCCMenuItemSetNormalImg + g_rt_slide);
            auto fn_set_sel = (void (*)(void *, void *))(yds_va::kCCMenuItemSetSelImg + g_rt_slide);
            auto fn_menu_create = (void *(*)())(yds_va::kCCMenuCreate + g_rt_slide);

            void *menu = fn_menu_create();
            if (menu) {
                void **mvt = *(void ***)menu;
                ((void (*)(void *, float, float))mvt[0x0c8 / 8])(menu, 0.0f, 0.0f);

                auto add_item = [&](void *norm, void *sel, const char *nm, float cx) {
                    void *it = (norm && sel) ? fn_item_create() : nullptr;
                    if (!it) return;
                    fn_set_norm(it, norm);
                    fn_set_sel(it, sel);
                    RtSetCocosNodeName(it, nm);
                    void **ivt = *(void ***)it;
                    ((void (*)(void *, float, float))ivt[0x0c8 / 8])(it, cx, btn_y);
                    ((void (*)(void *, void *, int))mvt[0x210 / 8])(menu, it, 1);
                };

                bool jp = JumputiIsJapaneseMode();
                add_item(
                    RtBuildDockWideBtnVisual(w_create, btn_h, "rt_pvp_ui/bt_com_002_003.png",
                                             jp ? "＋ ルーム作成" : "+ Create Lobby",
                                             jp ? "公開 / 4桁コード" : "Public or 4-Digit Code",
                                             {44, 16, 4, 255}, false),
                    RtBuildDockWideBtnVisual(w_create, btn_h, "rt_pvp_ui/bt_com_002_003.png",
                                             jp ? "＋ ルーム作成" : "+ Create Lobby",
                                             jp ? "公開 / 4桁コード" : "Public or 4-Digit Code",
                                             {44, 16, 4, 255}, true),
                    "rtCreateLobbyBtn", cx_create);

                add_item(
                    RtBuildDockWideBtnVisual(w_code, btn_h, "rt_pvp_ui/bt_com_001_011.png",
                                             jp ? "# コード入力" : "# Enter Code",
                                             jp ? "コードで参加" : "Join Friend Room",
                                             {8, 28, 48, 255}, false),
                    RtBuildDockWideBtnVisual(w_code, btn_h, "rt_pvp_ui/bt_com_001_011.png",
                                             jp ? "# コード入力" : "# Enter Code",
                                             jp ? "コードで参加" : "Join Friend Room",
                                             {8, 28, 48, 255}, true),
                    "rtEnterCodeBtn", cx_code);

                add_item(
                    RtBuildDockRefreshBtnVisual(w_ref, btn_h, false),
                    RtBuildDockRefreshBtnVisual(w_ref, btn_h, true),
                    "rtRefreshLobbyBtn", cx_ref);

                ((void (*)(void *, void *, int))dvt[0x218 / 8])(dock, menu, 5);
            }

            if (void *badge = fn_node_create()) {
                RtSetCocosNodeName(badge, "rtDockBadgeNode");
                void **bgvt = *(void ***)badge;
                ((void (*)(void *, float, float))bgvt[0x0c8 / 8])(
                    badge, cx_ref + w_ref * 0.5f - 4.0f, btn_y + btn_h * 0.5f - 4.0f);
                if (void *bsp = RtLoadBundlePngSprite("rt_pvp_ui/rt_badge_circle.png")) {
                    void **spvt = *(void ***)bsp;
                    ((void (*)(void *, float, float))spvt[0x090 / 8])(bsp, 0.86f, 0.86f);
                    ((void (*)(void *, void *, int))bgvt[0x218 / 8])(badge, bsp, 1);
                }
                if (void *blbl = RtCreateLabelTTF("0", 14.5f, {255, 255, 255, 255}, {24, 10, 4, 255}, 2)) {
                    RtSetCocosNodeName(blbl, "rtDockBadgeLabel");
                    void **lvt = *(void ***)blbl;
                    ((void (*)(void *, float, float))lvt[0x0c8 / 8])(blbl, 0.0f, 0.5f);
                    ((void (*)(void *, void *, int))bgvt[0x218 / 8])(badge, blbl, 2);
                }
                ((void (*)(void *, void *, int))dvt[0x218 / 8])(dock, badge, 8);
            }

            void **svt = *(void ***)self;
            ((void (*)(void *, void *, int))svt[0x218 / 8])(self, dock, 30);
            JLog(@"RT_PVP mounted Design #06 dock noframe (%.0fx%.0f @ y=%.1f safe_bot=%.1f)", dock_w, dock_h, dock_cy, dock_bottom);
        }
    }

    char cnt_buf[16];
    if (open_count > 99) snprintf(cnt_buf, sizeof(cnt_buf), "99+");
    else snprintf(cnt_buf, sizeof(cnt_buf), "%zu", open_count);
    if (dock) {
        if (void *badge = RtGetCocosChildByName(dock, "rtDockBadgeNode")) {
            if (void *blbl = RtGetCocosChildByName(badge, "rtDockBadgeLabel")) {
                void **lvt = *(void ***)blbl;
                std::string s(cnt_buf);
                ((void (*)(void *, const std::string &))lvt[0x580 / 8])(blbl, s);
            }
        }
    }

    float pager_y = dock_top + 28.0f;
    if (g_rt_prev_page_node) {
        void **pvt = *(void ***)g_rt_prev_page_node;
        ((void (*)(void *, float, float))pvt[0x0c8 / 8])(g_rt_prev_page_node, win_w * 0.16f, pager_y);
    }
    if (g_rt_next_page_node) {
        void **nvt = *(void ***)g_rt_next_page_node;
        ((void (*)(void *, float, float))nvt[0x0c8 / 8])(g_rt_next_page_node, win_w * 0.84f, pager_y);
    }
}

static void RtApplyLobbyCaption(void);

static bool hook_rival_init(void *self) {
    bool ok = g_orig_rival_init ? g_orig_rival_init(self) : true;
    if (!ok || !self) return ok;
    void *active_root = *(void **)((uint8_t *)self + 0x498);
    if (!active_root) active_root = *(void **)((uint8_t *)self + 0x330);
    void *root_node = active_root ? *(void **)((uint8_t *)active_root + 0x28) : nullptr;
    if (!g_rt_lobby_browser_mode) {
        if (root_node) {
            if (void *pl185 = RtFindSSNode(root_node, "pl_com_185")) {
                void **svt = *(void ***)pl185;
                void *cc = (svt && svt[0xf0 / 8]) ? ((void *(*)(void *))svt[0xf0 / 8])(pl185) : *(void **)((uint8_t *)pl185 + 0x28);
                RtSetSSPartVisible(pl185, cc, true, true);
            }
            if (void *ref = RtFindSSNode(root_node, "obj_bt_com_001_035")) {
                void **svt = *(void ***)ref;
                void *cc = (svt && svt[0xf0 / 8]) ? ((void *(*)(void *))svt[0xf0 / 8])(ref) : *(void **)((uint8_t *)ref + 0x28);
                RtSetSSPartVisible(ref, cc, true, true);
            }
        }
        return ok;
    }

    g_active_rival_view = self;
    g_rt_prev_page_node = nullptr;
    g_rt_next_page_node = nullptr;
    void *dir = ((void *(*)())(yds_va::kDirectorGetInstance + g_rt_slide))();
    float win_w = (dir && *(float *)((uint8_t *)dir + 0x190) > 200.0f) ? *(float *)((uint8_t *)dir + 0x190) : 640.0f;
    float win_h = (dir && *(float *)((uint8_t *)dir + 0x194) > 200.0f) ? *(float *)((uint8_t *)dir + 0x194) : 1136.0f;
    float dock_h = (win_h > 1220.0f) ? 94.0f : 88.0f;
    float pager_y = RtGetSafeAreaBottomCocos(win_h) + dock_h + 28.0f;

    void **self_vt = *(void ***)self;
    void *prev_btn = RtCreateCCBIButton("99_parts/p_bt_com_000_001.ccbi",
                                        JumputiIsJapaneseMode() ? "< 前へ" : "< Prev",
                                        "rtPrevPageBtn",
                                        (uint8_t *)self + 0x310,
                                        0.48f);
    if (prev_btn) {
        void **vt = *(void ***)prev_btn;
        ((void (*)(void *, float, float))vt[0x0c8 / 8])(prev_btn, win_w * 0.16f, pager_y);
        ((void (*)(void *, bool))vt[0x170 / 8])(prev_btn, false);
        ((void (*)(void *, void *, int))self_vt[0x218 / 8])(self, prev_btn, 32);
        g_rt_prev_page_node = prev_btn;
    }
    void *next_btn = RtCreateCCBIButton("99_parts/p_bt_com_000_001.ccbi",
                                        JumputiIsJapaneseMode() ? "次へ >" : "Next >",
                                        "rtNextPageBtn",
                                        (uint8_t *)self + 0x310,
                                        0.48f);
    if (next_btn) {
        void **vt = *(void ***)next_btn;
        ((void (*)(void *, float, float))vt[0x0c8 / 8])(next_btn, win_w * 0.84f, pager_y);
        ((void (*)(void *, bool))vt[0x170 / 8])(next_btn, false);
        ((void (*)(void *, void *, int))self_vt[0x218 / 8])(self, next_btn, 32);
        g_rt_next_page_node = next_btn;
    }

    size_t open_cnt = 0;
    {
        std::lock_guard<std::mutex> lk(g_lobbies_mu);
        open_cnt = g_rt_lobbies.size();
    }
    if (root_node) {
        RtEnsureDesign06Dock(self, root_node, open_cnt);
    }
    RtApplyLobbyCaption();
    RtEnsureRivalTouchable(self);
    JLog(@"RT_PVP hook_rival_init Design #06 self=%p root=%p open=%zu", self, root_node, open_cnt);
    return ok;
}

static void RtApplyLobbyBrowserUI(void *self) {
    if (!self || !g_rt_lobby_browser_mode) return;
    RtApplyLobbyCaption();
    void *active_root = *(void **)((uint8_t *)self + 0x498);
    if (!active_root) active_root = *(void **)((uint8_t *)self + 0x330);
    void *root_node = active_root ? *(void **)((uint8_t *)active_root + 0x28) : nullptr;
    if (!root_node) return;

    std::vector<LobbyCardEntry> snap;
    {
        std::lock_guard<std::mutex> lk(g_lobbies_mu);
        snap = g_rt_lobbies;
    }
    size_t open_count = snap.size();
    size_t total_pages = (open_count == 0) ? 1 : ((open_count + 3) / 4);
    if (g_rt_lobby_page < 0) g_rt_lobby_page = 0;
    if ((size_t)g_rt_lobby_page >= total_pages) g_rt_lobby_page = (int32_t)(total_pages - 1);
    size_t base_idx = (size_t)g_rt_lobby_page * 4;

    RtEnsureDesign06Dock(self, root_node, open_count);
    if (g_rt_prev_page_node) {
        void **cvt = *(void ***)g_rt_prev_page_node;
        ((void (*)(void *, bool))cvt[0x170 / 8])(g_rt_prev_page_node, total_pages > 1 && g_rt_lobby_page > 0);
    }
    if (g_rt_next_page_node) {
        void **cvt = *(void ***)g_rt_next_page_node;
        ((void (*)(void *, bool))cvt[0x170 / 8])(g_rt_next_page_node, total_pages > 1 && ((size_t)g_rt_lobby_page + 1 < total_pages));
    }

    RtHideSSNamedPart(root_node, "pl_dialog_000");
    RtHideSSNamedPart(root_node, "deco_dialog_000");
    RtHideSSNamedPart(root_node, "txt_c_c_not");

    char top_buf[160];
    bool is_hosting_wait = false;
    std::string host_code, host_vis;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_hosting_wait = rt_pvp::g_state.active && rt_pvp::g_state.is_host &&
                          !rt_pvp::g_state.in_battle && !rt_pvp::g_state.both_ready &&
                          rt_pvp::g_state.opponent_id == 0 && !rt_pvp::g_state.room_code.empty();
        host_code = rt_pvp::g_state.room_code;
        host_vis = rt_pvp::g_state.visibility;
    }
    if (is_hosting_wait) {
        if (host_vis == "private") {
            snprintf(top_buf, sizeof(top_buf),
                     JumputiIsJapaneseMode() ? "プライベートルーム #%s 待機中" : "Hosting Private #%s - Share code!",
                     host_code.c_str());
        } else {
            snprintf(top_buf, sizeof(top_buf),
                     JumputiIsJapaneseMode() ? "ロビー #%s 待機中（キャンセル可）" : "Hosting #%s - Waiting (Cancel or Back)",
                     host_code.c_str());
        }
    } else if (open_count == 0) {
        snprintf(top_buf, sizeof(top_buf), "%s",
                 JumputiIsJapaneseMode() ? "公開ロビーがありません - ルーム作成またはコード入力！" : "No open lobbies yet - tap Create Lobby or Enter Code!");
    } else if (total_pages > 1) {
        snprintf(top_buf, sizeof(top_buf),
                 JumputiIsJapaneseMode() ? "挑戦するロビーを選択 (%d/%zu)" : "Select a lobby to challenge! (Page %d/%zu)",
                 (int)g_rt_lobby_page + 1, total_pages);
    } else {
        snprintf(top_buf, sizeof(top_buf), "%s",
                 JumputiIsJapaneseMode() ? "挑戦するロビーを選択してください！" : "Select a lobby to challenge!");
    }
    RtSetSSLabelText(root_node, "txt_c_c_rival", top_buf);

    for (int i = 0; i < 4; ++i) {
        char card_nm[32];
        snprintf(card_nm, sizeof(card_nm), "obj_pl_para_025_%02d", i);
        void *card_ss = RtFindSSNode(root_node, card_nm);
        if (!card_ss) continue;
        void **cvt = *(void ***)card_ss;
        void *card_cc = ((void *(*)(void *))cvt[0xf0 / 8])(card_ss);

        size_t g_idx = base_idx + (size_t)i;
        if (g_idx >= open_count) {
            RtSetSSPartVisible(card_ss, card_cc, false, true);
            continue;
        }
        RtSetSSPartVisible(card_ss, card_cc, true, true);
        if (!card_cc) continue;

        const LobbyCardEntry &e = snap[g_idx];
        RtHideSSNamedPart(card_cc, "txt_c_c_secret");
        RtHideSSNamedPart(card_cc, "obj_pl_footer_005");
        RtHideSSNamedPart(card_cc, "dummy_enblem_official");

        RtSetSSLabelText(card_cc, "txt_l_c_pt", JumputiIsJapaneseMode() ? "戦績" : "Record");
        char rec_buf[32];
        snprintf(rec_buf, sizeof(rec_buf), "%dW-%dL", e.wins, e.losses);
        RtSetSSLabelText(card_cc, "txt_r_c_ptnum", rec_buf);

        char win_buf[48];
        if (e.visibility == "private" && !e.room_code.empty()) {
            snprintf(win_buf, sizeof(win_buf), "Private #%s", e.room_code.c_str());
        } else if (JumputiIsJapaneseMode()) {
            snprintf(win_buf, sizeof(win_buf), "%d連勝", e.streak);
        } else {
            snprintf(win_buf, sizeof(win_buf), "Streak: %d", e.streak);
        }
        RtSetSSLabelText(card_cc, "txt_c_c_win", win_buf);
        RtSetSSLabelText(card_cc, "txt_c_c_winpt", "");

        if (e.power > 0) {
            RtSetSSLabelText(card_cc, "txt_r_c_num", RtFormatCommaInt(e.power).c_str());
        }

        void *join_ss = RtFindSSNode(card_cc, "obj_bt_com_002_014");
        if (join_ss) {
            void **jvt = *(void ***)join_ss;
            void *join_cc = (jvt && jvt[0xf0 / 8]) ? ((void *(*)(void *))jvt[0xf0 / 8])(join_ss) : *(void **)((uint8_t *)join_ss + 0x28);
            *(uint8_t *)((uint8_t *)join_ss + 0x88) = 1;
            if (jvt && jvt[0xd0 / 8]) ((void (*)(void *, bool, bool))jvt[0xd0 / 8])(join_ss, true, true);
            if (join_cc) {
                RtSetSSPartVisible(nullptr, join_cc, true, true);
                const char *jtxt = e.is_self
                    ? (JumputiIsJapaneseMode() ? "キャンセル" : "Cancel")
                    : (JumputiIsJapaneseMode() ? "参加" : "Join");
                RtSetSSLabelText(join_cc, "txt_c_c_title", jtxt);
            }
        }
        void *chk_ss = RtFindSSNode(card_cc, "obj_bt_com_001_028");
        if (chk_ss) {
            void **chvt = *(void ***)chk_ss;
            void *chk_cc = (chvt && chvt[0xf0 / 8]) ? ((void *(*)(void *))chvt[0xf0 / 8])(chk_ss) : *(void **)((uint8_t *)chk_ss + 0x28);
            RtSetSSPartVisible(chk_ss, chk_cc, true, true);
        }
    }
    RtEnsureRivalTouchable(self);
}

static void RtRebuildRivalModelsOnView(void *rival_view) {
    if (!rival_view || !g_rt_lobby_browser_mode) return;
    auto fn_new = (void *(*)(size_t))(yds_va::kOperatorNew + g_rt_slide);
    auto fn_del = (void (*)(void *))(yds_va::kOperatorDelete + g_rt_slide);
    auto fn_ret = (void (*)(void *))(yds_va::kRefRetain + g_rt_slide);
    auto fn_rel = (void (*)(void *))(yds_va::kRefRelease + g_rt_slide);

    std::vector<void *> models;
    {
        std::lock_guard<std::mutex> lk(g_lobbies_mu);
        size_t open_count = g_rt_lobbies.size();
        size_t total_pages = (open_count == 0) ? 1 : ((open_count + 3) / 4);
        if (g_rt_lobby_page < 0) g_rt_lobby_page = 0;
        if ((size_t)g_rt_lobby_page >= total_pages) g_rt_lobby_page = (int32_t)(total_pages - 1);
        size_t base_idx = (size_t)g_rt_lobby_page * 4;
        for (size_t i = base_idx; i < open_count && models.size() < 4; ++i) {
            if (g_rt_lobbies[i].rival_model) models.push_back(g_rt_lobbies[i].rival_model);
        }
    }
    bool created_dummy = false;
    if (models.empty()) {
        NSDictionary *dummy = @{
            @"room_code": @"0000", @"player_id": @1, @"player_name": @"No Open Lobbies",
            @"player_rank": @1, @"current_point": @0, @"emblem_id": @1001, @"icon_filename": @""
        };
        void *dm = RtCreateRivalModelFromLobbyDictOnMain(dummy);
        if (dm) { models.push_back(dm); created_dummy = true; }
    }
    while (models.size() < 4 && !models.empty()) {
        models.push_back(models[0]);
    }
    if (models.empty()) return;

    void **old_b = *(void ***)((uint8_t *)rival_view + 0x4a0);
    void **old_e = *(void ***)((uint8_t *)rival_view + 0x4a8);
    void **new_buf = (void **)fn_new(models.size() * sizeof(void *));
    for (size_t i = 0; i < models.size(); ++i) {
        new_buf[i] = models[i];
        fn_ret(models[i]);
    }
    *(void ***)((uint8_t *)rival_view + 0x4a0) = new_buf;
    *(void ***)((uint8_t *)rival_view + 0x4a8) = new_buf + models.size();
    *(void ***)((uint8_t *)rival_view + 0x4b0) = new_buf + models.size();

    if (old_b) {
        for (void **it = old_b; it < old_e; ++it) {
            if (*it) fn_rel(*it);
        }
        fn_del(old_b);
    }
    if (created_dummy) fn_rel(models[0]);

    *(uint8_t *)((uint8_t *)new_buf[0] + 0xb8) = 1;
    if (g_orig_setup_rival_data) g_orig_setup_rival_data(rival_view);
    *(uint8_t *)((uint8_t *)new_buf[0] + 0xb8) = 0;
    RtApplyLobbyBrowserUI(rival_view);
}

static void RtApplyLobbyCaption(void) {
    void **ph = (void **)(yds_va::kHeaderViewInstPtr + g_rt_slide);
    void *hdr = ph ? *ph : nullptr;
    if (hdr) {
        auto fn_cap = (void (*)(void *, const std::string &))(yds_va::kHeaderViewSetCaption + g_rt_slide);
        std::string cap(JumputiIsJapaneseMode() ? "リアルタイム対戦ロビー" : "Real-Time PvP Lobbies");
        fn_cap(hdr, cap);
    }
}

static void hook_rival_setup_view(void *self) {
    if (g_orig_rival_setup_view) g_orig_rival_setup_view(self);
    if (!g_rt_lobby_browser_mode || !self) return;
    g_active_rival_view = self;
    RtApplyLobbyCaption();
    RtApplyLobbyBrowserUI(self);
    uint8_t touch_ok = *(uint8_t *)((uint8_t *)self + 0x4e0);
    uint8_t gl_lock = *(uint8_t *)(0x10283793d + g_rt_slide);
    JLog(@"RT_PVP hook_rival_setup_view(+0x648) self=%p touchOk=%d glLock=%d trans=%d",
         self, (int)touch_ok, (int)gl_lock, RtIsTransitioning() ? 1 : 0);
}

static void hook_rival_exit_650(void *self, uint32_t code) {
    if (self && self == g_active_rival_view) g_active_rival_view = nullptr;
    if (g_orig_rival_exit_650) g_orig_rival_exit_650(self, code);
}

static void hook_rival_activated(void *self, bool active) {
    if (g_orig_rival_activated) g_orig_rival_activated(self, active);
    if (!g_rt_lobby_browser_mode) return;
    g_active_rival_view = self;
    RtApplyLobbyCaption();
    RtApplyLobbyBrowserUI(self);
    if (active) {
        dispatch_async(RtLobbyNetQueue(), ^{
            [JumputiRtPvpHud refreshLobbyBrowserSyncAndUpdate];
        });
    }
    uint8_t touch_ok = *(uint8_t *)((uint8_t *)self + 0x4e0);
    uint8_t gl_lock = *(uint8_t *)(0x10283793d + g_rt_slide);
    JLog(@"RT_PVP hook_rival_activated(+0x668) self=%p active=%d touchOk=%d glLock=%d trans=%d",
         self, active ? 1 : 0, (int)touch_ok, (int)gl_lock, RtIsTransitioning() ? 1 : 0);
}

static void hook_rival_deactivated(void *self, bool animated) {
    if (self && self == g_active_rival_view) g_active_rival_view = nullptr;
    if (g_orig_rival_deactivated) g_orig_rival_deactivated(self, animated);
}

static void hook_setup_rival_data(void *self) {
    bool unmasked = false;
    void *slot0 = nullptr;
    if (g_rt_lobby_browser_mode && self) {
        void **mb = *(void ***)((uint8_t *)self + 0x4a0);
        void **me = *(void ***)((uint8_t *)self + 0x4a8);
        if (mb && me > mb && mb[0]) {
            slot0 = mb[0];
            *(uint8_t *)((uint8_t *)slot0 + 0xb8) = 1;
            unmasked = true;
        }
    }
    if (g_orig_setup_rival_data) g_orig_setup_rival_data(self);
    if (unmasked && slot0) {
        *(uint8_t *)((uint8_t *)slot0 + 0xb8) = 0;
    }
    if (g_rt_lobby_browser_mode && self) {
        RtApplyLobbyBrowserUI(self);
    }
}

static void hook_setup_list_upd(void *self) {
    if (g_orig_setup_list_upd) g_orig_setup_list_upd(self);
    if (g_rt_lobby_browser_mode && self) {
        RtApplyLobbyBrowserUI(self);
    }
}

static bool RtHandleRivalTouch(void *self, void *node) {
    if (!node) return false;
    void *matched_btn = nullptr;
    std::string nm = RtResolveTouchButtonName(node, &matched_btn);
    JLog(@"RT_PVP rival touch node=%s matched=%p mode=%d trans=%d self=%p",
         !nm.empty() ? nm.c_str() : "(null)",
         matched_btn,
         g_rt_lobby_browser_mode ? 1 : 0,
         RtIsTransitioning() ? 1 : 0,
         self);
    if (!g_rt_lobby_browser_mode || !self || RtIsTransitioning()) return false;
    if (nm.empty()) return false;

    if (nm == "rtCreateLobbyBtn") {
        dispatch_async(dispatch_get_main_queue(), ^{ [JumputiRtPvpHud showCreateLobbyDialog]; });
        return true;
    }
    if (nm == "rtEnterCodeBtn") {
        dispatch_async(dispatch_get_main_queue(), ^{ [JumputiRtPvpHud showEnterCodeDialog]; });
        return true;
    }
    if (nm == "rtPrevPageBtn") {
        if (g_rt_lobby_page > 0) {
            g_rt_lobby_page -= 1;
            RtRebuildRivalModelsOnView(self);
        }
        return true;
    }
    if (nm == "rtNextPageBtn") {
        size_t cnt = 0;
        {
            std::lock_guard<std::mutex> lk(g_lobbies_mu);
            cnt = g_rt_lobbies.size();
        }
        if (((size_t)g_rt_lobby_page + 1) * 4 < cnt) {
            g_rt_lobby_page += 1;
            RtRebuildRivalModelsOnView(self);
        }
        return true;
    }
    if (nm == "obj_bt_com_001_035") {
        dispatch_async(RtLobbyNetQueue(), ^{
            [JumputiRtPvpHud refreshLobbyBrowserSyncAndUpdate];
        });
        return true;
    }
    if (nm == "bt_000") {
        RtCancelHostedLobbyOnExit(false);
        RtResetLobbyBrowserState();
        return false;
    }
    if (nm == "obj_bt_com_002_014" || nm == "obj_bt_com_001_028" || nm == "img_dummybadge_00") {
        void *cur_p = matched_btn ? matched_btn : node;
        void *p = *(void **)((uint8_t *)cur_p + 0x190);
        std::string pstr;
        while (p) {
            std::string pn = RtNodeOrCompName(p);
            if (pn.rfind("obj_pl_para_025_", 0) == 0) {
                pstr = pn;
                break;
            }
            p = *(void **)((uint8_t *)p + 0x190);
        }
        int idx = -1;
        if (pstr.size() >= 18) idx = atoi(pstr.c_str() + 16);

        LobbyCardEntry chosen;
        bool valid = false;
        {
            std::lock_guard<std::mutex> lk(g_lobbies_mu);
            size_t g_idx = (idx >= 0) ? ((size_t)g_rt_lobby_page * 4 + (size_t)idx) : SIZE_MAX;
            if (g_idx < g_rt_lobbies.size()) {
                chosen = g_rt_lobbies[g_idx];
                valid = true;
            }
        }
        if (!valid) return true;

        if (nm == "obj_bt_com_001_028") {
            auto fn_new = (void *(*)(size_t))(yds_va::kOperatorNew + g_rt_slide);
            auto fn_ret = (void (*)(void *))(yds_va::kRefRetain + g_rt_slide);
            auto fn_create_pv = (void *(*)(YdsRawVec *, int))(yds_va::kRivalPartyViewCreate + g_rt_slide);
            void *target_model = chosen.rival_model;
            if (!target_model) return true;
            void **vbuf = (void **)fn_new(4 * sizeof(void *));
            for (int k = 0; k < 4; ++k) {
                vbuf[k] = target_model;
                fn_ret(target_model);
            }
            YdsRawVec vec{ vbuf, vbuf + 4, vbuf + 4 };
            *(uint8_t *)((uint8_t *)target_model + 0xb8) = 1;
            void *pview = fn_create_pv(&vec, 0);
            *(uint8_t *)((uint8_t *)target_model + 0xb8) = 0;
            RtReleaseYdsModelVec(&vec);
            if (pview) RtPushScene(pview);
            return true;
        }

        if (chosen.is_self) {
            NSString *rc = [NSString stringWithUTF8String:chosen.room_code.c_str()];
            int64_t self_pid = chosen.player_id > 0 ? chosen.player_id : RtGetLocalPlayerId();
            {
                std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
                if (rt_pvp::g_state.active && rt_pvp::g_state.room_code == chosen.room_code) {
                    g_rt_local_ended = true;
                    g_self_host_lobby_dict = nil;
                    rt_pvp::g_state.reset_locked();
                } else {
                    g_self_host_lobby_dict = nil;
                }
            }
            [JumputiRtPvpHud hideReadyWaitOverlay];
            [JumputiRtPvpHud refreshTimerPill];
            [JumputiRtPvpHud cancelLobbyAsync:rc playerId:self_pid thenRefresh:YES];
            return true;
        }
        RtSetSelectedLobbyRival(chosen.rival_model);
        NSString *code = [NSString stringWithUTF8String:chosen.room_code.c_str()];
        int64_t hpid = chosen.player_id;
        dispatch_async(RtLobbyNetQueue(), ^{
            [JumputiRtPvpHud joinLobbyWithCode:code hostPlayerId:hpid];
        });
        return true;
    }
    return false;
}

static void hook_rival_touch(void *self, void *touch, void *node) {
    if (RtHandleRivalTouch(self, node)) return;
    if (g_orig_rival_touch) g_orig_rival_touch(self, touch, node);
}

static void hook_rival_touch_310(void *subobj, void *touch, void *node) {
    if (RtHandleRivalTouch((uint8_t *)subobj - 0x310, node)) return;
    if (g_orig_rival_touch_310) g_orig_rival_touch_310(subobj, touch, node);
}

static int32_t RtGetUnitSeq(void *unit_model) {
    if (!unit_model) return -1;
    auto fn_get = (int32_t (*)(void *))(yds_va::kUnitGetSeq + g_rt_slide);
    return fn_get(unit_model);
}

static NSDictionary *RtExtractPickerSelectionDict(void *picker) {
    if (!picker) return nil;
    void *psv = *(void **)((uint8_t *)picker + 0x348);
    if (!psv) return nil;
    void **psv_vt = *(void ***)psv;
    if (!psv_vt || !psv_vt[0x20 / 8]) return nil;
    void *team = ((void *(*)(void *))psv_vt[0x20 / 8])(psv);
    if (!team) return nil;

    int32_t deck_no = *(const int32_t *)((const uint8_t *)team + 0x50);
    int32_t legend_id = *(const int32_t *)((const uint8_t *)team + 0x88);
    void **mbeg = *(void ***)((uint8_t *)team + 0x70);
    void **mend = *(void ***)((uint8_t *)team + 0x78);
    NSMutableArray *members = [NSMutableArray array];
    if (mbeg && mend >= mbeg && (size_t)(mend - mbeg) <= 8) {
        for (void **it = mbeg; it < mend; ++it) {
            void *m = *it;
            if (!m) continue;
            int32_t main_seq = *(const int32_t *)((const uint8_t *)m + 0x58);
            if (main_seq <= 0) {
                void *mu = *(void **)((uint8_t *)m + 0x60);
                if (mu) main_seq = RtGetUnitSeq(mu);
            }
            NSMutableArray *sups = [NSMutableArray array];
            void **sbeg = *(void ***)((uint8_t *)m + 0x80);
            void **send = *(void ***)((uint8_t *)m + 0x88);
            const int32_t *ibeg = *(const int32_t **)((const uint8_t *)m + 0x68);
            const int32_t *iend = *(const int32_t **)((const uint8_t *)m + 0x70);
            size_t scnt = (sbeg && send >= sbeg && (size_t)(send - sbeg) <= 6) ? (size_t)(send - sbeg) : 0;
            size_t icnt = (ibeg && iend >= ibeg && (size_t)(iend - ibeg) <= 6) ? (size_t)(iend - ibeg) : 0;
            size_t sup_n = (scnt > icnt) ? scnt : icnt;
            for (size_t k = 0; k < sup_n; ++k) {
                int32_t sseq = (k < scnt && sbeg[k]) ? RtGetUnitSeq(sbeg[k]) : 0;
                if (sseq <= 0 && k < icnt) sseq = ibeg[k];
                if (sseq > 0) [sups addObject:@(sseq)];
            }
            [members addObject:@{
                @"folder_unit_no": @(main_seq),
                @"support_folder_units": sups,
            }];
        }
    }
    return @{
        @"deck_no": @(deck_no),
        @"legend_character_id": @(legend_id),
        @"members": members,
    };
}

static void RtApplyFreshOppDictToPicker(void *picker, NSDictionary *oppDict) {
    if (![oppDict isKindOfClass:[NSDictionary class]]) return;
    void *fresh_rival = RtCreateRivalModelFromLobbyDictOnMain(oppDict);
    if (!fresh_rival) return;
    auto fn_ret = (void (*)(void *))(yds_va::kRefRetain + g_rt_slide);
    auto fn_rel = (void (*)(void *))(yds_va::kRefRelease + g_rt_slide);
    auto fn_map_assign = (void (*)(void *, void *, uint64_t))(yds_va::kMapAssign + g_rt_slide);
    auto fn_vec_assign = (void (*)(void *, const void *))(yds_va::kVecTeamMemberCopyAssign + g_rt_slide);
    auto fn_set_sortie_leg = (void (*)(void *, void *))(yds_va::kSortieSetEnemyLegend + g_rt_slide);

    int valid = RtCountTeamNonNullUnits(fresh_rival);
    if (valid > 0 && valid < 4) RtTrimNullTeamMembers(fresh_rival);
    void *new_team = *(void **)((uint8_t *)fresh_rival + 0xe8);
    void *new_leg = *(void **)((uint8_t *)fresh_rival + 0xf0);
    void *fresh_fs_head = *(void **)((uint8_t *)fresh_rival + 0xd0);
    float fresh_fs_load = *(float *)((uint8_t *)fresh_rival + 0xe0);

    void *old_rival = picker ? *(void **)((uint8_t *)picker + 0x350) : g_selected_lobby_rival;
    if (old_rival && valid > 0) {
        void *old_team = *(void **)((uint8_t *)old_rival + 0xe8);
        if (new_team && old_team != new_team) {
            fn_ret(new_team);
            *(void **)((uint8_t *)old_rival + 0xe8) = new_team;
            if (old_team) fn_rel(old_team);
        }
        void *old_leg = *(void **)((uint8_t *)old_rival + 0xf0);
        if (old_leg != new_leg) {
            if (new_leg) fn_ret(new_leg);
            *(void **)((uint8_t *)old_rival + 0xf0) = new_leg;
            if (old_leg) fn_rel(old_leg);
        }
        fn_map_assign((uint8_t *)old_rival + 0xc0, fresh_fs_head, 0);
        *(float *)((uint8_t *)old_rival + 0xe0) = fresh_fs_load;
        memcpy((uint8_t *)old_rival + 0x50, (const uint8_t *)fresh_rival + 0x50, 12);
        JLog(@"RT_PVP updated picker rival=%p in-place with fresh opp team=%p (units=%d fs_load=%.2f)",
             old_rival, new_team, valid, fresh_fs_load);
    }

    // Also update PvPBattleSortieModel (*(*(picker + 0x330) + 0x30)) because
    // PvPTeamPickerView::battleStart reads enemy_party (+0x100), enemy_legend (+0x118),
    // and friendship_settings (+0xd8/+0xf8) from sortie_model rather than old_rival!
    void *keeper1 = picker ? *(void **)((uint8_t *)picker + 0x330) : nullptr;
    void *sortie = keeper1 ? *(void **)((uint8_t *)keeper1 + 0x30) : nullptr;
    if (sortie && valid > 0 && new_team) {
        void **sb = *(void ***)((uint8_t *)sortie + 0x100);
        void **se = *(void ***)((uint8_t *)sortie + 0x108);
        if (sb && se > sb) {
            for (void **it = sb; it < se; ++it) {
                if (*it) fn_rel(*it);
            }
            *(void ***)((uint8_t *)sortie + 0x108) = sb;
        }
        fn_vec_assign((uint8_t *)sortie + 0x100, (const uint8_t *)new_team + 0x70);
        fn_set_sortie_leg(sortie, new_leg);
        fn_map_assign((uint8_t *)sortie + 0xd8, fresh_fs_head, 0);
        *(float *)((uint8_t *)sortie + 0xf8) = fresh_fs_load;
        JLog(@"RT_PVP updated sortie_model=%p with fresh opp units/legend/friendship!", sortie);
    }

    fn_rel(fresh_rival);
}

static bool RtHandlePickerTouch(void *picker, void *node) {
    if (!node || !picker) return false;
    std::string nm = RtResolveTouchButtonName(node, nullptr);
    if (nm == "bt_000") {
        bool do_forfeit = false;
        std::string forfeit_room;
        int64_t forfeit_pid = 0;
        {
            std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
            if (rt_pvp::g_state.active && !rt_pvp::g_state.in_battle) {
                do_forfeit = true;
                forfeit_room = rt_pvp::g_state.room_code;
                forfeit_pid = rt_pvp::g_state.local_player_id;
                g_rt_local_ended = true;
            }
        }
        RtDismissPickerPreparingOverlay(picker);
        RtClearMatchKeepBrowser();
        [JumputiRtPvpHud hideReadyWaitOverlay];
        [JumputiRtPvpHud refreshTimerPill];
        if (do_forfeit) {
            NSString *rcStr = [NSString stringWithUTF8String:forfeit_room.c_str()] ?: @"";
            [JumputiRtPvpHud cancelLobbyAsync:rcStr playerId:forfeit_pid thenRefresh:YES];
            JLog(@"RT_PVP picker Back (bt_000) -> forfeited room=%@ cleanly (kept lobby browser mode=%d)",
                 rcStr, g_rt_lobby_browser_mode ? 1 : 0);
        } else if (g_rt_lobby_browser_mode) {
            dispatch_async(RtLobbyNetQueue(), ^{ [JumputiRtPvpHud refreshLobbyBrowserSyncAndUpdate]; });
        }
    }
    return false;
}

static void hook_picker_touch(void *self, void *touch, void *node) {
    if (RtHandlePickerTouch(self, node)) return;
    if (g_orig_picker_touch) g_orig_picker_touch(self, touch, node);
}

static void hook_picker_touch_320(void *subobj, void *touch, void *node) {
    if (RtHandlePickerTouch((uint8_t *)subobj - 0x320, node)) return;
    if (g_orig_picker_touch_320) g_orig_picker_touch_320(subobj, touch, node);
}

static void hook_picker_on_start(void *self, void *a1, void *a2, void *touch, void *evt) {
    bool intercept = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        intercept = rt_pvp::g_state.active && !rt_pvp::g_state.both_ready && !g_rt_picker_ready_confirmed && !g_rt_picker_ready_bypass;
    }
    if (intercept) {
        g_active_picker_view = self;
        g_picker_pending_x1 = a1;
        g_picker_pending_x2 = a2;
        g_picker_pending_touch = nullptr;
        g_picker_pending_evt = nullptr;
        auto fn_ret = (void (*)(void *))(yds_va::kRefRetain + g_rt_slide);
        if (touch) { fn_ret(touch); g_picker_pending_touch = touch; }
        if (evt) { fn_ret(evt); g_picker_pending_evt = evt; }
        JLog(@"RT_PVP intercepted PvPTeamPickerView::onStart(%p) -> ready handshake", self);
        dispatch_async(dispatch_get_main_queue(), ^{
            [JumputiRtPvpHud showReadyWaitOverlay];
        });
        return;
    }
    if (g_orig_picker_on_start) g_orig_picker_on_start(self, a1, a2, touch, evt);
}

static void RtProceedPickerAfterBothReady(void) {
    void *picker = g_active_picker_view;
    void *a1 = g_picker_pending_x1;
    void *a2 = g_picker_pending_x2;
    void *touch = g_picker_pending_touch;
    void *evt = g_picker_pending_evt;
    bool from_bs = g_picker_from_battle_start;
    if (!picker || (!from_bs && !touch && !evt)) return;
    bool aborted = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        aborted = g_rt_local_ended || !rt_pvp::g_state.active;
    }
    if (aborted) {
        RtDismissPickerPreparingOverlay(picker);
        g_picker_from_battle_start = false;
        g_picker_pending_x1 = g_picker_pending_x2 = g_picker_pending_touch = g_picker_pending_evt = nullptr;
        auto fn_rel = (void (*)(void *))(yds_va::kRefRelease + g_rt_slide);
        if (touch) fn_rel(touch);
        if (evt) fn_rel(evt);
        return;
    }
    g_rt_picker_ready_confirmed = true;
    g_picker_from_battle_start = false;
    g_picker_pending_x1 = g_picker_pending_x2 = g_picker_pending_touch = g_picker_pending_evt = nullptr;
    if (g_latest_opp_dict) {
        NSArray *oppUnits = [g_latest_opp_dict[@"party_info"][@"units"] isKindOfClass:[NSArray class]]
            ? g_latest_opp_dict[@"party_info"][@"units"] : @[];
        NSMutableArray *oppIds = [NSMutableArray array];
        for (NSDictionary *u in oppUnits) {
            id cid = [u isKindOfClass:[NSDictionary class]] ? u[@"main_unit"][@"character_id"] : nil;
            if (cid) [oppIds addObject:cid];
        }
        JLog(@"RT_PVP both ready -> opp=[%@] units=%lu",
             [oppIds componentsJoinedByString:@","], (unsigned long)oppUnits.count);
        RtApplyFreshOppDictToPicker(picker, g_latest_opp_dict);
    }
    if (g_selected_lobby_rival) {
        RtTrimNullTeamMembers(g_selected_lobby_rival);
    }
    g_rt_picker_ready_bypass = true;
    if (from_bs && g_orig_picker_battle_start) {
        JLog(@"RT_PVP both ready -> proceeding PvPTeamPickerView::battleStart(%p)", picker);
        g_orig_picker_battle_start(picker, a1, a2);
    } else if (g_orig_picker_on_start) {
        JLog(@"RT_PVP both ready -> proceeding PvPTeamPickerView::onStart(%p)", picker);
        g_orig_picker_on_start(picker, a1, a2, touch, evt);
    }
    g_rt_picker_ready_bypass = false;
    auto fn_rel = (void (*)(void *))(yds_va::kRefRelease + g_rt_slide);
    if (touch) fn_rel(touch);
    if (evt) fn_rel(evt);
}

static void hook_picker_battle_start(void *self, void *a1, void *a2) {
    bool is_rt = false;
    bool intercept = false;
    int64_t opp_id = 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_rt = rt_pvp::g_state.active;
        opp_id = rt_pvp::g_state.opponent_id;
        intercept = is_rt && !rt_pvp::g_state.both_ready && !g_rt_picker_ready_confirmed && !g_rt_picker_ready_bypass;
    }
    if (is_rt && self) {
        g_active_picker_view = self;
        if (opp_id > 0) {
            void *rmodel = *(void **)((uint8_t *)self + 0x350);
            if (rmodel && *(int32_t *)((uint8_t *)rmodel + 0x5c) == 0) {
                *(int32_t *)((uint8_t *)rmodel + 0x5c) = (int32_t)opp_id;
            }
            if (rmodel && *(int32_t *)((uint8_t *)rmodel + 0x60) == 0) {
                *(int32_t *)((uint8_t *)rmodel + 0x60) = (int32_t)opp_id;
            }
        }
    }
    if (intercept) {
        RtDismissPickerPreparingOverlay(self);
        g_picker_from_battle_start = true;
        g_picker_pending_x1 = a1;
        g_picker_pending_x2 = a2;
        JLog(@"RT_PVP intercepted PvPTeamPickerView::battleStart(%p) -> ready handshake", self);
        dispatch_async(dispatch_get_main_queue(), ^{
            [JumputiRtPvpHud showReadyWaitOverlay];
        });
        return;
    }
    if (!is_rt) JLog(@"PVP_DIAG hook_picker_battle_start ENTER self=%p", self);
    if (g_orig_picker_battle_start) g_orig_picker_battle_start(self, a1, a2);
    if (!is_rt) JLog(@"PVP_DIAG hook_picker_battle_start EXIT self=%p", self);
}

static void RtLockSymmetricPvpCoeffs(void *info_model) {
    if (!info_model) return;
    void **vt = *(void ***)info_model;
    if (!vt || !vt[0x4b0 / 8]) return;
    void *rule = ((void *(*)(void *))vt[0x4b0 / 8])(info_model);
    if (!rule) {
        JLog(@"RT_PVP COEFF_LOCK info=%p rule=null", info_model);
        return;
    }
    uint8_t *r = (uint8_t *)rule;
    float old_uhp = *(float *)(r + 0x50);
    float old_ehp = *(float *)(r + 0x54);
    float old_uatk = *(float *)(r + 0x58);
    float old_eatk = *(float *)(r + 0x5c);
    *(float *)(r + 0x50) = 8.0f;   // unit_hp_coefficient
    *(float *)(r + 0x54) = 8.0f;   // enemy_hp_coefficient
    *(float *)(r + 0x58) = 1.0f;   // unit_attack_coefficient
    *(float *)(r + 0x5c) = 1.0f;   // enemy_attack_coefficient
    *(float *)(r + 0x60) = 1.0f;   // unit_heal_coefficient
    *(float *)(r + 0x64) = 1.0f;   // enemy_heal_coefficient
    *(float *)(r + 0x68) = 1.0f;   // unit_normal_attack_coefficient
    *(float *)(r + 0x6c) = 1.0f;   // enemy_normal_attack_coefficient
    *(float *)(r + 0x78) = 1.3f;   // attribute_good_affinity_rate
    *(float *)(r + 0x7c) = 0.7f;   // attribute_bad_affinity_rate
    *(float *)(r + 0x80) = 2.7f;   // legend_gauge_rate
    JLog(@"RT_PVP COEFF_LOCK info=%p rule=%p hp=%.2f/%.2f->8/8 atk=%.2f/%.2f->1/1",
         info_model, rule, old_uhp, old_ehp, old_uatk, old_eatk);
}

static void RtSeedBattleInformationModel(void *info_model, uint32_t seed, int64_t opp_id) {
    if (!info_model || seed == 0) return;
    void **vt = *(void ***)info_model;
    if (!vt) return;
    uint64_t s = (uint64_t)seed;
    ((void (*)(void *, uint64_t))vt[0x228 / 8])(info_model, s);
    ((void (*)(void *, uint64_t))vt[0x618 / 8])(info_model, s);
    ((void (*)(void *, uint64_t))vt[0x638 / 8])(info_model, s);
    ((void (*)(void *, uint64_t))vt[0x658 / 8])(info_model, s);
    ((void (*)(void *, uint64_t))vt[0x678 / 8])(info_model, s);
    ((void (*)(void *, uint64_t))vt[0x698 / 8])(info_model, s);
    ((void (*)(void *, uint64_t))vt[0x628 / 8])(info_model, 0);
    ((void (*)(void *, uint64_t))vt[0x648 / 8])(info_model, 0);
    ((void (*)(void *, uint64_t))vt[0x668 / 8])(info_model, 0);
    ((void (*)(void *, uint64_t))vt[0x688 / 8])(info_model, 0);
    ((void (*)(void *, uint64_t))vt[0x6a8 / 8])(info_model, 0);
    if (opp_id > 0) {
        int32_t cur_opp = ((int32_t (*)(void *))vt[0x410 / 8])(info_model);
        if (cur_opp <= 0) {
            ((void (*)(void *, int32_t))vt[0x418 / 8])(info_model, (int32_t)opp_id);
        }
    }
    RtLockSymmetricPvpCoeffs(info_model);
    JLog(@"RT_PVP seeded BattleInformationModel=%p seed=%u opp=%lld", info_model, seed, opp_id);
}

using FnConvertToBattle = void *(*)(void *, void *, void *);
static FnConvertToBattle g_orig_convert_to_battle = nullptr;

static bool g_rt_decide_first_seeded = false;

static void *hook_convert_to_battle(void *info_model, void *a1, void *a2) {
    bool is_rt = false;
    uint32_t seed = 0;
    int64_t opp_id = 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_rt = rt_pvp::g_state.active;
        if (is_rt) {
            g_rt_decide_first_seeded = false;
            seed = rt_pvp::g_state.rng_seed;
            opp_id = rt_pvp::g_state.opponent_id;
            rt_pvp::g_state.auto_allowed = true;
            rt_pvp::g_state.local_auto_enabled = false;
            rt_pvp::g_state.local_auto_atomic.store(false, std::memory_order_release);
            rt_pvp::g_state.in_battle = false;
            rt_pvp::g_state.turn_number = 1;
            rt_pvp::g_state.local_timed_out_turn = 0;
            rt_pvp::g_state.local_timeout_sent_turn = 0;
            rt_pvp::g_state.remote_timed_out_turn = 0;
            rt_pvp::g_state.remote_completed_turn = 0;
            rt_pvp::g_state.streamed_actions_this_turn = 0;
            rt_pvp::g_state.turn_ready_notified_for = 0;
            rt_pvp::g_state.local_timeout_cooldown = 0.0;
            rt_pvp::g_state.last_sent_seq = -1;
            rt_pvp::g_state.local_actions.clear();
            rt_pvp::g_state.remote_actions.clear();
        }
    }
    if (is_rt && seed != 0) {
        if (info_model) RtSeedBattleInformationModel(info_model, seed, opp_id);
        RtSeedAllRandomGenerators();
        JLog(@"RT_PVP hook_convert_to_battle info=%p seed=%u opp=%lld", info_model, seed, opp_id);
    } else if (!is_rt) {
        JLog(@"PVP_DIAG hook_convert_to_battle ENTER info=%p", info_model);
    }
    void *res = g_orig_convert_to_battle ? g_orig_convert_to_battle(info_model, a1, a2) : nullptr;
    if (!is_rt) JLog(@"PVP_DIAG hook_convert_to_battle EXIT res=%p", res);
    return res;
}

static void hook_goto_battle(void *a0, void *a1, void *a2) {
    bool is_rt = false;
    uint32_t seed = 0;
    int64_t opp_id = 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) {
            is_rt = true;
            seed = rt_pvp::g_state.rng_seed;
            opp_id = rt_pvp::g_state.opponent_id;
        }
    }
    if (is_rt && seed != 0) {
        if (g_active_picker_view) {
            void *holder = *(void **)((uint8_t *)g_active_picker_view + 0x338);
            void *info_model = holder ? *(void **)((uint8_t *)holder + 0x40) : nullptr;
            if (info_model) {
                RtSeedBattleInformationModel(info_model, seed, opp_id);
            }
        }
        RtSeedAllRandomGenerators();
    } else if (!is_rt) {
        JLog(@"PVP_DIAG hook_goto_battle ENTER sortie=%p", a0);
    }
    g_rt_picker_ready_confirmed = false;
    g_active_picker_view = nullptr;
    g_latest_opp_dict = nil;
    if (g_orig_goto_battle) g_orig_goto_battle(a0, a1, a2);
    if (!is_rt) JLog(@"PVP_DIAG hook_goto_battle EXIT sortie=%p", a0);
}

// =========================================================================
// Battle Engine, Sync, RNG & AutoPlay Hooks
// =========================================================================
using FnSceneCreatePuzzle      = void (*)(void *, void *);
using FnSceneGetBool           = bool (*)(void *);
using FnSceneSetBool           = void (*)(void *, bool);
using FnSceneGiveup            = void (*)(void *, bool);
using FnStateInit              = void (*)(void *);
using FnStateUpdate            = void (*)(void *, float);
using FnStateEnd               = void (*)(void *);
using FnOnDataReceived         = void (*)(void *, const rt_pvp::InputData &);
using FnStartCpuInput          = void (*)(void *, float);
using FnEnemyGetInputType      = int (*)(void *);
using FnEnemyStartInput        = void (*)(void *, int);
using FnEnemyInvokeAction      = void (*)(void *, const rt_pvp::InputData &);
using FnEnemyToPuzzleInput     = void (*)(void *, void *);
using FnActionIsNext           = bool (*)(void *);
using FnChangePhase            = void (*)(void *);
using FnRandomLoad             = void (*)(void *);
using FnUpdateEnemyMaxAct      = void (*)(void *);
using FnCreateAIActionLayer    = void *(*)(int);
using FnGetRemainingTime       = float (*)(void *);

using FnSceneGetInt            = int32_t (*)(void *);
using FnSceneSetInt            = void (*)(void *, int32_t);

static FnSceneCreatePuzzle      g_orig_create_puzzle = nullptr;
static FnSceneGetBool           g_orig_get_skill_skip = nullptr;
static FnSceneGetInt            g_orig_get_game_speed = nullptr;
static FnSceneSetBool           g_orig_set_skill_skip = nullptr;
static FnSceneSetInt            g_orig_set_game_speed = nullptr;
static FnSceneGetBool           g_orig_get_auto_setting = nullptr;
static FnSceneGetBool           g_orig_get_auto_perm = nullptr;
static FnSceneSetBool           g_orig_set_auto_setting = nullptr;
static FnSceneGiveup            g_orig_giveup_battle = nullptr;
static FnStateInit              g_orig_battle_start_init = nullptr;
static FnStateInit              g_orig_decide_first_init = nullptr;
static FnStateInit              g_orig_ability_setup = nullptr;
static FnStateInit              g_orig_player_init = nullptr;
static FnStateUpdate            g_orig_player_update = nullptr;
static FnStateEnd               g_orig_player_end = nullptr;
static FnOnDataReceived         g_orig_player_on_data = nullptr;
static FnStartCpuInput          g_orig_player_start_cpu = nullptr;
static FnStateInit              g_orig_enemy_init = nullptr;
static FnStateInit              g_orig_enemy_init_cpu = nullptr;
static FnStartCpuInput          g_orig_enemy_start_cpu = nullptr;
static FnSceneSetBool           g_orig_enemy_update_auto = nullptr;
static FnStateUpdate            g_orig_enemy_update = nullptr;
static FnStateEnd               g_orig_enemy_end = nullptr;
static FnOnDataReceived         g_orig_enemy_on_data = nullptr;
static FnEnemyInvokeAction      g_orig_enemy_invoke_action = nullptr;
static FnEnemyGetInputType      g_orig_enemy_get_input_type = nullptr;
static FnEnemyStartInput        g_orig_enemy_start_input = nullptr;
static FnEnemyToPuzzleInput     g_orig_enemy_to_puzzle = nullptr;
static FnActionIsNext           g_orig_action_end_is_next = nullptr;
static FnActionIsNext           g_orig_party_end_is_next = nullptr;
static FnActionIsNext           g_orig_enemy_end_is_next = nullptr;
static FnChangePhase            g_orig_action_end_change_phase = nullptr;
static FnStateUpdate            g_orig_pvp_scene_update = nullptr;
static FnStateUpdate            g_orig_pvp_scene_update_10 = nullptr;
static FnStateUpdate            g_orig_pvp_scene_update_20 = nullptr;
static FnStateInit              g_orig_pvp_result_init = nullptr;
static FnStateUpdate            g_orig_pvp_result_update = nullptr;
static FnRandomLoad             g_orig_rng_load = nullptr;
static FnUpdateEnemyMaxAct      g_orig_update_enemy_max = nullptr;
static FnStateInit              g_orig_update_first_side = nullptr;
static FnCreateAIActionLayer    g_orig_create_ai_layer = nullptr;
static FnGetRemainingTime       g_orig_get_remaining_time = nullptr;

static NSString *RtBuildActionsJson(int32_t turnNumber, const std::vector<rt_pvp::InputData> &actions, bool turnComplete, int64_t playerId, const std::string &roomCode, NSString *postTurnHash = nil) {
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:actions.size()];
    for (const auto &a : actions) {
        NSString *rawB64 = [[NSData dataWithBytes:a.raw length:64] base64EncodedStringWithOptions:0];
        [arr addObject:@{
            @"seq": @(a.seq()),
            @"type": @(a.type()),
            @"val": @(a.val()),
            @"sender_id": @(a.sender_id()),
            @"x": @(a.x()),
            @"y": @(a.y()),
            @"char_idx": @(a.char_idx()),
            @"support_idx": @(a.support_idx()),
            @"transform_idx": @(a.transform_idx()),
            @"target_idx": @(a.target_idx()),
            @"raw": rawB64 ?: @"",
        }];
    }
    NSMutableDictionary *payload = [@{
        @"room_code": [NSString stringWithUTF8String:roomCode.c_str()] ?: @"",
        @"player_id": @(playerId),
        @"turn_number": @(turnNumber),
        @"actions": arr,
        @"turn_complete": @(turnComplete),
    } mutableCopy];
    if (turnComplete && postTurnHash.length > 0) {
        payload[@"post_turn_hash"] = postTurnHash;
    }
    NSData *d = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    return d.length > 0 ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"{}";
}

static std::string RtComputePostTurnHash(int32_t turn_no, int32_t cur_side) {
    if (turn_no <= 0 || (cur_side != 0 && cur_side != 1)) return "";
    using FnDynCast = void *(*)(const void *, const void *, const void *, ptrdiff_t);
    auto fn_dc = (FnDynCast)(yds_va::kDynamicCast + g_rt_slide);
    void *raw_party = ((void *(*)())(yds_va::kPartyNodeGet + g_rt_slide))();
    void *party_node = raw_party
        ? fn_dc(raw_party, (const void *)(yds_va::kTypeinfoFloorNode + g_rt_slide),
                (const void *)(yds_va::kTypeinfoPartyNode + g_rt_slide), 0x80)
        : nullptr;
    void *raw_floor = ((void *(*)())(yds_va::kFloorNodeGet + g_rt_slide))();
    void *floor_node = raw_floor
        ? fn_dc(raw_floor, (const void *)(yds_va::kTypeinfoFloorNode + g_rt_slide),
                (const void *)(yds_va::kTypeinfoBattleFloorNode + g_rt_slide), 0x88)
        : nullptr;
    if (!party_node || !floor_node) return "";
    int my_hp = ((int (*)(void *))(yds_va::kPartyGetCurrentHp + g_rt_slide))(party_node);
    void *fm = *(void **)((uint8_t *)floor_node + 0x28);
    int opp_hp = fm ? RtGetParamInt(fm, "hp", -1) : -1;
    int opp_max = ((int (*)(void *))(yds_va::kFloorGetMaxHp + g_rt_slide))(floor_node);
    if (opp_hp < 0) opp_hp = opp_max;
    if (opp_max > 0 && opp_hp > opp_max) opp_hp = opp_max;
    if (opp_hp < 0) opp_hp = 0;
    void *pvp_node = RtGetPVPNode();
    void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
    int round_no = pm ? RtGetParamInt(pm, "round_count", 0) : 0;
    bool local_is_host = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        local_is_host = rt_pvp::g_state.is_host;
    }
    int host_hp = local_is_host ? my_hp : opp_hp;
    int guest_hp = local_is_host ? opp_hp : my_hp;
    if (turn_no == 1) {
        int my_max = -1;
        void **pvtb = *(void ***)party_node;
        if (pvtb && pvtb[0x40 / 8]) {
            my_max = ((int (*)(void *))(pvtb[0x40 / 8]))(party_node);
        }
        float unit_hp_coeff = ((float (*)())(0x100769db0 + g_rt_slide))();
        float enemy_hp_coeff = ((float (*)())(0x100769e70 + g_rt_slide))();
        float unit_atk_coeff = ((float (*)())(0x100769df0 + g_rt_slide))();
        float enemy_atk_coeff = ((float (*)())(0x100769eb0 + g_rt_slide))();
        void *cfg = ((void *(*)())(0x1006f1d48 + g_rt_slide))();
        float unit_hp_cfg = -1.0f;
        float enemy_hp_cfg = -1.0f;
        if (cfg) {
            std::string ku("PVPUnitHp");
            void *pu = ((void *(*)(void *, const std::string &))(0x1008a8e7c + g_rt_slide))(cfg, ku);
            if (pu) unit_hp_cfg = *(const float *)((const uint8_t *)pu + 0x44);
            std::string ke("PVPEnemyHp");
            void *pe = ((void *(*)(void *, const std::string &))(0x1008a8e7c + g_rt_slide))(cfg, ke);
            if (pe) enemy_hp_cfg = *(const float *)((const uint8_t *)pe + 0x44);
        }
        JLog(@"RT_PVP HP_AUDIT t=1 is_host=%d my_hp=%d my_max=%d opp_hp=%d opp_max=%d round=%d "
             @"unit_hp_coeff=%.3f enemy_hp_coeff=%.3f unit_atk_coeff=%.3f enemy_atk_coeff=%.3f "
             @"PVPUnitHp=%.3f PVPEnemyHp=%.3f",
             local_is_host ? 1 : 0, my_hp, my_max, opp_hp, opp_max, round_no,
             unit_hp_coeff, enemy_hp_coeff, unit_atk_coeff, enemy_atk_coeff,
             unit_hp_cfg, enemy_hp_cfg);
    }
    char buf[96];
    snprintf(buf, sizeof(buf), "t%d:r%d:h%d:g%d", (int)turn_no, round_no, host_hp, guest_hp);
    return std::string(buf);
}

static void RtFlushLocalSkipOnce(void *action_end_state, int32_t finished_turn, const std::string &local_hash) {
    std::string room;
    int64_t pid = 0;
    std::vector<rt_pvp::InputData> to_send;
    bool already_timeout_done = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (!rt_pvp::g_state.active) return;
        room = rt_pvp::g_state.room_code;
        pid = rt_pvp::g_state.local_player_id;
        already_timeout_done = (rt_pvp::g_state.local_timeout_sent_turn == finished_turn);
        if (rt_pvp::g_state.streamed_actions_this_turn == 0 && rt_pvp::g_state.local_actions.empty()) {
            rt_pvp::InputData skip;
            skip.raw[0x00] = 1;
            skip.set_type(0x26);
            to_send.push_back(skip);
        }
        rt_pvp::g_state.streamed_actions_this_turn = 0;
        rt_pvp::g_state.local_actions.clear();
    }
    (void)action_end_state;
    if (already_timeout_done) return;
    NSString *h = local_hash.empty() ? nil : [NSString stringWithUTF8String:local_hash.c_str()];
    NSString *body = RtBuildActionsJson(finished_turn, to_send, true, pid, room, h);
    [JumputiRtPvpHud sendActionsBatchAsync:body];
}

static void hook_create_puzzle_layer(void *self, void *deck) {
    bool is_rt = false;
    int32_t desired = 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_rt = rt_pvp::g_state.active;
        if (is_rt) {
            rt_pvp::g_state.auto_allowed = true;
            rt_pvp::g_state.local_auto_enabled = false;
            rt_pvp::g_state.local_auto_atomic.store(false, std::memory_order_release);
            rt_pvp::g_state.in_battle = true;
            desired = rt_pvp::g_state.first_side;
        }
    }
    if (is_rt) {
        g_active_pvp_scene = self;
        g_last_completed_turn_hook = 0;
        g_rt_local_ended = false;
        g_pending_remote_win_result = 0;
        g_forced_pvp_result = 0;
        g_suppress_complete_report = false;
        RtResetLobbyBrowserState();
        dispatch_async(dispatch_get_main_queue(), ^{
            [JumputiRtPvpHud hideReadyWaitOverlay];
            [JumputiRtPvpHud setTopButtonVisible:NO];
            [JumputiRtPvpHud refreshTimerPill];
        });
        RtSeedAllRandomGenerators();
        RtLockFirstSideInPVPNode();
        void *pvp_node = RtGetPVPNode();
        if (pvp_node) {
            void *pm = *(void **)((uint8_t *)pvp_node + 0x28);
            if (pm) RtSetParamInt(pm, "current_side", desired);
        }
        JLog(@"RT_PVP hook_create_puzzle_layer scene=%p in_battle=1 desired=%d", self, desired);
    } else {
        JLog(@"PVP_DIAG hook_create_puzzle_layer ENTER scene=%p", self);
    }
    if (g_orig_create_puzzle) g_orig_create_puzzle(self, deck);
    if (!is_rt) {
        JLog(@"PVP_DIAG hook_create_puzzle_layer EXIT scene=%p", self);
    } else {
        void *pvp_node = RtGetPVPNode();
        if (pvp_node) {
            void *pm = *(void **)((uint8_t *)pvp_node + 0x28);
            if (pm) RtSetParamInt(pm, "current_side", -1);
        }
        if (self) {
            *(uint8_t *)((uint8_t *)self + 0x4a0) = 1; // pvpSkillIntroSkip = ON
            *(int32_t *)((uint8_t *)self + 0x4a4) = 4; // pvpGameSpeed = 4.0x (table[4] = 4.0f; table[3] = 2.0f)
            *(uint8_t *)((uint8_t *)self + 0x4a8) = 0; // local auto = OFF
        }
    }
}

static bool hook_pvp_get_skill_skip(void *self) {
    if (rt_pvp::g_state.active_atomic.load(std::memory_order_acquire)) {
        if (self) *(uint8_t *)((uint8_t *)self + 0x4a0) = 1;
        return true;
    }
    return g_orig_get_skill_skip ? g_orig_get_skill_skip(self) : true;
}

static int32_t hook_pvp_get_game_speed(void *self) {
    if (rt_pvp::g_state.active_atomic.load(std::memory_order_acquire)) {
        if (self) *(int32_t *)((uint8_t *)self + 0x4a4) = 4;
        return 4;
    }
    return g_orig_get_game_speed ? g_orig_get_game_speed(self) : 4;
}

static void hook_pvp_set_skill_skip(void *self, bool enabled) {
    if (rt_pvp::g_state.active_atomic.load(std::memory_order_acquire)) {
        if (self) *(uint8_t *)((uint8_t *)self + 0x4a0) = 1;
        return;
    }
    if (g_orig_set_skill_skip) g_orig_set_skill_skip(self, enabled);
}

static void hook_pvp_set_game_speed(void *self, int32_t speed) {
    if (rt_pvp::g_state.active_atomic.load(std::memory_order_acquire)) {
        if (self) *(int32_t *)((uint8_t *)self + 0x4a4) = 4;
        return;
    }
    if (g_orig_set_game_speed) g_orig_set_game_speed(self, speed);
}

static bool hook_pvp_auto_setting(void *self) {
    if (rt_pvp::g_state.active_atomic.load(std::memory_order_acquire)) {
        bool v = rt_pvp::g_state.local_auto_atomic.load(std::memory_order_acquire);
        if (self) *(uint8_t *)((uint8_t *)self + 0x4a8) = v ? 1 : 0;
        return v;
    }
    return g_orig_get_auto_setting ? g_orig_get_auto_setting(self) : false;
}

static bool hook_pvp_auto_perm(void *self) {
    if (rt_pvp::g_state.active_atomic.load(std::memory_order_acquire)) return true;
    return g_orig_get_auto_perm ? g_orig_get_auto_perm(self) : false;
}

static void hook_pvp_set_auto_setting(void *self, bool enabled) {
    if (rt_pvp::g_state.active_atomic.load(std::memory_order_acquire)) {
        rt_pvp::g_state.local_auto_atomic.store(enabled, std::memory_order_release);
        if (rt_pvp::g_state.mu.try_lock()) {
            rt_pvp::g_state.local_auto_enabled = enabled;
            rt_pvp::g_state.mu.unlock();
        }
        if (self) *(uint8_t *)((uint8_t *)self + 0x4a8) = enabled ? 1 : 0;
        return;
    }
    if (g_orig_set_auto_setting) g_orig_set_auto_setting(self, enabled);
}

static void hook_giveup_battle(void *self, bool sleep_lock) {
    bool was_active = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) {
            was_active = true;
            rt_pvp::g_state.active = false;
            rt_pvp::g_state.active_atomic.store(false, std::memory_order_release);
            rt_pvp::g_state.in_battle = false;
            rt_pvp::g_state.local_auto_enabled = false;
            rt_pvp::g_state.local_auto_atomic.store(false, std::memory_order_release);
            rt_pvp::g_state.poll_running = false;
            rt_pvp::g_state.local_actions.clear();
            rt_pvp::g_state.remote_actions.clear();
        }
    }
    if (was_active) {
        g_rt_local_ended = true;
        g_pending_remote_win_result = 0;
        g_forced_pvp_result = 0;
        g_active_pvp_scene = nullptr;
        g_rt_picker_ready_confirmed = false;
        [JumputiRtPvpHud sendBattleResultAsync:YES winnerId:0];
        dispatch_async(dispatch_get_main_queue(), ^{ [JumputiRtPvpHud refreshTimerPill]; });
    }
    if (g_orig_giveup_battle) g_orig_giveup_battle(self, sleep_lock);
}

static void hook_rng_load(void *self) {
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) return;
    }
    if (g_orig_rng_load) g_orig_rng_load(self);
}

static void hook_pvp_battle_start_init(void *self) {
    bool is_rt = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_rt = rt_pvp::g_state.active;
    }
    if (is_rt) {
        RtSeedAllRandomGenerators();
        RtLockFirstSideInPVPNode();
    }
    if (g_orig_battle_start_init) g_orig_battle_start_init(self);
    if (is_rt) RtLockFirstSideInPVPNode();
}

static void hook_decide_first_init(void *self) {
    bool is_rt = false;
    int32_t desired = 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_rt = rt_pvp::g_state.active;
        desired = rt_pvp::g_state.first_side;
    }
    if (is_rt) {
        if (!g_rt_decide_first_seeded) {
            g_rt_decide_first_seeded = true;
            RtSeedAllRandomGenerators();
        } else {
            JLog(@"RT_PVP decide_first skipped re-seed on later round");
        }
        void *pvp_node = RtGetPVPNode();
        void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
        if (pm) {
            RtSetParamInt(pm, "first_side", desired);
            RtSetParamInt(pm, "current_side", -1);
        }
    }
    if (!is_rt) JLog(@"PVP_DIAG hook_decide_first_init ENTER self=%p", self);
    if (g_orig_decide_first_init) g_orig_decide_first_init(self);
    if (!is_rt) JLog(@"PVP_DIAG hook_decide_first_init EXIT self=%p", self);
    if (is_rt) {
        RtLockFirstSideInPVPNode(false);
        void *pvp_node = RtGetPVPNode();
        void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
        int32_t post_first = pm ? RtGetParamInt(pm, "first_side", -99) : -99;
        int32_t post_cur = pm ? RtGetParamInt(pm, "current_side", -99) : -99;
        JLog(@"RT_PVP decide_first desired=%d post_first=%d post_cur=%d pvp_node=%p", desired, post_first, post_cur, pvp_node);
    }
}

static int32_t RtGetBattleConfigInt(const char *key, int32_t def_val) {
    if (!key) return def_val;
    auto fn_cfg = (void *(*)())(yds_va::kBattleConfigGetInst + g_rt_slide);
    auto fn_entry = (void *(*)(void *, const std::string &))(yds_va::kBattleConfigGetEntry + g_rt_slide);
    void *cfg = fn_cfg();
    if (!cfg) return def_val;
    std::string ks(key);
    void *ent = fn_entry(cfg, ks);
    return ent ? *(int32_t *)((uint8_t *)ent + 0x40) : def_val;
}

static void hook_update_first_side(void *self) {
    bool is_rt = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_rt = rt_pvp::g_state.active;
    }
    if (is_rt) {
        RtLockFirstSideInPVPNode();
        return;
    }
    if (g_orig_update_first_side) g_orig_update_first_side(self);
}

static void hook_update_enemy_max_action(void *self) {
    if (g_orig_update_enemy_max) g_orig_update_enemy_max(self);
    bool is_rt = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_rt = rt_pvp::g_state.active;
    }
    if (!is_rt || !self) return;
    void *pm = *(void **)((uint8_t *)self + 0x28);
    if (!pm) return;
    int32_t enemy_base = RtGetBattleConfigInt("PVPEnemyTapCount", 0);
    int32_t unit_base = RtGetBattleConfigInt("PVPUnitTapCount", 0);
    int32_t diff = enemy_base - unit_base;
    int32_t cur_enemy_max = RtGetParamInt(pm, "max_enemy_action_count", 0);
    if (diff > 0 && cur_enemy_max > diff) {
        RtSetParamInt(pm, "max_enemy_action_count", cur_enemy_max - diff);
    } else if (cur_enemy_max > 0) {
        int32_t party_max = RtGetParamInt(pm, "max_action_count", 0);
        if (party_max > 0 && diff == 0) {
            RtSetParamInt(pm, "max_enemy_action_count", party_max);
        }
    }
}

static void RtSetAbilityPhaseSide(void *pvp_node, int32_t side) {
    if (pvp_node) {
        void *pm = *(void **)((uint8_t *)pvp_node + 0x28);
        if (pm) RtSetParamInt(pm, "current_side", side);
    }
    void **pscene = (void **)(yds_va::kGlobalBattleScenePtr + g_rt_slide);
    void *scene = pscene ? *pscene : nullptr;
    if (scene) {
        // PVPBattleSceneBase puzzle layers: Side 0 = +0x550, Side 1 = +0x558, active = +0x320
        void *target_puzzle = *(void **)((uint8_t *)scene + (side == 0 ? 0x550 : 0x558));
        if (target_puzzle) {
            *(void **)((uint8_t *)scene + 0x320) = target_puzzle;
        }
    }
}

static void hook_pvp_ability_setup_skills(void *self) {
    bool is_rt = false;
    bool enemy_first = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_rt = rt_pvp::g_state.active;
        enemy_first = is_rt && (rt_pvp::g_state.local_player_id > rt_pvp::g_state.opponent_id);
    }
    if (!is_rt) {
        if (g_orig_ability_setup) g_orig_ability_setup(self);
        return;
    }
    void *pvp_node = RtGetPVPNode();
    void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
    int32_t orig_side = pm ? RtGetParamInt(pm, "current_side", 0) : 0;

    auto run_party = [&]() {
        RtSetAbilityPhaseSide(pvp_node, 0);
        ((void (*)(void *))(yds_va::kAbilitySetUpSkillsBase + g_rt_slide))(self);
    };
    auto run_enemy = [&]() {
        RtSetAbilityPhaseSide(pvp_node, 1);
        struct RawVec3 { char *b = nullptr; char *e = nullptr; char *c = nullptr; ~RawVec3() {} };
        void **pf = (void **)(yds_va::kGlobalBattleFieldPtr + g_rt_slide);
        void *field = pf ? *pf : nullptr;
        void *area = field ? *(void **)((uint8_t *)field + 0x70) : nullptr;
        void *floor = area ? ((void *(*)(void *))(yds_va::kAreaGetCurrentFloor + g_rt_slide))(area) : nullptr;
        if (floor) {
            auto fn_del = (void (*)(void *))(yds_va::kOperatorDelete + g_rt_slide);
            auto fn_vec_dtor = (void (*)(void *))(yds_va::kSkillInvokedDataDtor + g_rt_slide);
            void **fvt = *(void ***)floor;
            RawVec3 enemies = ((RawVec3 (*)(void *))fvt[0x40 / 8])(floor);
            for (char *it = enemies.b; enemies.b && it < enemies.e; it += 8) {
                void *enemy = *(void **)it;
                if (!enemy) continue;
                void **evt = *(void ***)enemy;
                RawVec3 invoked = ((RawVec3 (*)(void *))evt[0xf0 / 8])(enemy);
                // 0x10073ce94 is std::vector<SkillInvokedData>::~vector() — call ONCE on &invoked!
                fn_vec_dtor(&invoked);
            }
            if (enemies.b) fn_del(enemies.b);
        }
    };

    if (enemy_first) {
        run_enemy();
        run_party();
    } else {
        run_party();
        run_enemy();
    }
    RtSetAbilityPhaseSide(pvp_node, orig_side);
    void **pscene = (void **)(yds_va::kGlobalBattleScenePtr + g_rt_slide);
    void *scene = pscene ? *pscene : nullptr;
    if (scene) {
        void *p0 = *(void **)((uint8_t *)scene + 0x550);
        if (p0) *(void **)((uint8_t *)scene + 0x320) = p0;
    }
}

static void hook_player_init(void *self) {
    int32_t notify_turn = 0;
    bool is_rt = false;
    int32_t cur_side = -1;
    int32_t cur_turn = 1;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) {
            is_rt = true;
            rt_pvp::g_state.local_timeout_cooldown = 0.0;
            rt_pvp::g_state.last_sent_seq = -1;
            rt_pvp::g_state.streamed_actions_this_turn = 0;
            rt_pvp::g_state.local_actions.clear();
            cur_turn = rt_pvp::g_state.turn_number;
            void *pvp_node = RtGetPVPNode();
            void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
            cur_side = pm ? RtGetParamInt(pm, "current_side", 0) : 0;
            if (cur_side == 0 && cur_turn > rt_pvp::g_state.turn_ready_notified_for) {
                rt_pvp::g_state.turn_ready_notified_for = cur_turn;
                notify_turn = cur_turn;
            }
        }
    }
    if (is_rt) {
        JLog(@"RT_PVP player_init turn=%d side=%d notify=%d", cur_turn, cur_side, notify_turn);
    }
    if (g_orig_player_init) g_orig_player_init(self);
    if (notify_turn > 0) {
        [JumputiRtPvpHud notifyBattleTurnReady:notify_turn];
    }
}

static void RtCheckPendingRemoteWin(void *scene);

static void hook_player_update(void *self, float dt) {
    void *win_scene = nullptr;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (g_pending_remote_win_result != 0) win_scene = g_active_pvp_scene;
    }
    if (win_scene) {
        RtCheckPendingRemoteWin(win_scene);
        return;
    }
    bool send_timeout_skip = false;
    int32_t cur_state = self ? *(int32_t *)((uint8_t *)self + 0xd8) : -1;
    uintptr_t deque_len = self ? *(uintptr_t *)((uint8_t *)self + 0xc8) : 1;
    void *pvp_node = RtGetPVPNode();
    void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
    int32_t cur_side = pm ? RtGetParamInt(pm, "current_side", 0) : 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active && cur_side == 0 &&
            rt_pvp::g_state.local_timed_out_turn == rt_pvp::g_state.turn_number) {
            if (cur_state == 0 && deque_len == 0) {
                rt_pvp::g_state.local_timeout_cooldown -= (double)dt;
                if (rt_pvp::g_state.local_timeout_cooldown <= 0.0) {
                    rt_pvp::g_state.local_timeout_cooldown = 0.10;
                    rt_pvp::g_state.local_timeout_sent_turn = rt_pvp::g_state.turn_number;
                    send_timeout_skip = true;
                }
            }
        }
    }
    if (send_timeout_skip && self && g_orig_player_on_data) {
        ((void (*)(void *))(yds_va::kPlayerInputStopCpu + g_rt_slide))(self);
        rt_pvp::InputData skip;
        skip.raw[0x00] = 1;
        skip.set_sender_id(*(int32_t *)((uint8_t *)self + 0x80));
        skip.set_type(0x26);
        rt_pvp::g_state.injecting_local_timeout = true;
        g_orig_player_on_data(self, skip);
        rt_pvp::g_state.injecting_local_timeout = false;
    }
    if (g_orig_player_update) g_orig_player_update(self, dt);
}

static void hook_player_end(void *self) {
    if (g_orig_player_end) g_orig_player_end(self);
}

static void hook_player_on_data(void *self, const rt_pvp::InputData &data) {
    bool stream_now = false;
    std::string room;
    int64_t pid = 0;
    int32_t turn = 1;
    rt_pvp::InputData copy = data;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active && !rt_pvp::g_state.injecting_local_timeout) {
            if (rt_pvp::g_state.local_timed_out_turn == rt_pvp::g_state.turn_number) return;
            int32_t t = data.type();
            if (t == 0x16 || t == 0x17 || t == 0x19 || t == 0x21 || t == 0x26 || t == 0x29) {
                int32_t s = data.sender_id();
                if (t == 0x26 || s > rt_pvp::g_state.last_sent_seq) {
                    if (s > rt_pvp::g_state.last_sent_seq) {
                        rt_pvp::g_state.last_sent_seq = s;
                    }
                    copy.raw[0x00] = 1;
                    copy.raw[0x01] = 0;
                    copy.raw[0x02] = 0;
                    copy.raw[0x03] = 0;
                    rt_pvp::g_state.streamed_actions_this_turn += 1;
                    rt_pvp::g_state.local_actions.push_back(copy);
                    stream_now = true;
                    room = rt_pvp::g_state.room_code;
                    pid = rt_pvp::g_state.local_player_id;
                    turn = rt_pvp::g_state.turn_number;
                }
            }
        }
    }
    if (stream_now) {
        JLog(@"RT_PVP local_action turn=%d type=0x%x seq=%d sender=%d x=%d y=%d tf=%d ch=%d sup=%d",
             turn, copy.type(), copy.seq(), copy.sender_id(), copy.x(), copy.y(), (int)copy.transform_idx(), (int)copy.char_idx(), (int)copy.support_idx());
        std::vector<rt_pvp::InputData> single{ copy };
        NSString *body = RtBuildActionsJson(turn, single, false, pid, room);
        [JumputiRtPvpHud sendActionsBatchAsync:body];
    }
    if (g_orig_player_on_data) g_orig_player_on_data(self, data);
}

static void hook_player_on_data_thn(void *subobj, const rt_pvp::InputData &data) {
    hook_player_on_data((uint8_t *)subobj - 0x78, data);
}

static void hook_player_start_cpu(void *self, float delay) {
    bool block = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) {
            void *pvp_node = RtGetPVPNode();
            void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
            int32_t side = pm ? RtGetParamInt(pm, "current_side", 0) : 0;
            if (side == 1 || !rt_pvp::g_state.local_auto_enabled) block = true;
        }
    }
    if (block) return;
    if (g_orig_player_start_cpu) g_orig_player_start_cpu(self, delay);
}

static void hook_enemy_init(void *self) {
    bool is_rt = false;
    int32_t cur_turn = 1;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_rt = rt_pvp::g_state.active;
        cur_turn = rt_pvp::g_state.turn_number;
    }
    if (is_rt) {
        void *pvp_node = RtGetPVPNode();
        void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
        int32_t cur_side = pm ? RtGetParamInt(pm, "current_side", -1) : -1;
        JLog(@"RT_PVP enemy_init turn=%d side=%d", cur_turn, cur_side);
    }
    if (g_orig_enemy_init) g_orig_enemy_init(self);
}

static void hook_enemy_init_cpu(void *self) {
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) return;
    }
    if (g_orig_enemy_init_cpu) g_orig_enemy_init_cpu(self);
}

static void hook_enemy_start_cpu(void *self, float delay) {
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) return;
    }
    if (g_orig_enemy_start_cpu) g_orig_enemy_start_cpu(self, delay);
}

static void hook_enemy_update_auto(void *self, bool enabled) {
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) return;
    }
    if (g_orig_enemy_update_auto) g_orig_enemy_update_auto(self, enabled);
}

static void RtPerformSide1Transform(void *state_self, const rt_pvp::InputData &data, const char *fromTag) {
    if (!state_self) return;
    *(int32_t *)((uint8_t *)state_self + 0xd8) = 4;
    void *puzzle = *(void **)((uint8_t *)state_self + 0x100);
    if (puzzle) {
        struct RtGridPos { uint8_t flag; uint8_t pad[3]; int32_t x; int32_t y; } pos{1, {0,0,0}, -1, -1};
        ((void (*)(void *, const RtGridPos *))(yds_va::kPuzzlePreviewFix + g_rt_slide))((uint8_t *)puzzle + 0x388, &pos);
    }
    void *field = *(void **)(yds_va::kGlobalBattleFieldPtr + g_rt_slide);
    void *area = field ? *(void **)((uint8_t *)field + 0x70) : nullptr;
    void *enemy_floor = area ? ((void *(*)(void *))(yds_va::kAreaGetCurrentFloor + g_rt_slide))(area) : nullptr;
    void *enemy_char = nullptr;
    int ch_idx = (int)data.char_idx();
    if (enemy_floor && *(void ***)enemy_floor) {
        void **fvt = *(void ***)enemy_floor;
        if (fvt[0x48 / 8]) {
            enemy_char = ((void *(*)(void *, int))fvt[0x48 / 8])(enemy_floor, ch_idx);
        }
    }
    void **cvt = (enemy_char && *(void ***)enemy_char) ? *(void ***)enemy_char : nullptr;
    uintptr_t fn_tf_addr = cvt ? (uintptr_t)cvt[0x198 / 8] : 0;
    uintptr_t text_lo = 0x100005b88ULL + (uintptr_t)g_rt_slide;
    uintptr_t text_hi = 0x101e61614ULL + (uintptr_t)g_rt_slide;
    bool fn_valid = (fn_tf_addr >= text_lo && fn_tf_addr < text_hi);
    int res = -1;
    int switched = 0;
    if (fn_valid && enemy_char) {
        void *bscene = *(void **)(yds_va::kGlobalBattleScenePtr + g_rt_slide);
        if (bscene && *(void ***)bscene) {
            void *panel = *(void **)((uint8_t *)bscene + 0x3c8);
            if (panel) {
                ((void (*)(void *))(yds_va::kDismissInputUi + g_rt_slide))(panel);
            }
            void **svt = *(void ***)bscene;
            if (svt[0x160 / 8]) ((void (*)(void *))svt[0x160 / 8])(bscene);
        }
        bool tf_ok = ((bool (*)(void *))fn_tf_addr)(enemy_char);
        res = tf_ok ? 1 : 0;
        if (!tf_ok && field) {
            ((void (*)(void *, int))(yds_va::kFieldAddTurnAction + g_rt_slide))(field, 1);
        }
        void *mgr = *(void **)((uint8_t *)state_self + 0x40);
        if (mgr) {
            ((void (*)(void *, void *, int))(yds_va::kPvpStateSwitch + g_rt_slide))(mgr, state_self, 0x0c);
            switched = 1;
        }
    }
    JLog(@"RT_PVP 0x19 [%s] ch=%d tf=%d floor=%p enemy_char=%p fn=%p valid=%d res=%d sw=%d",
         fromTag, ch_idx, (int)data.transform_idx(), enemy_floor, enemy_char, (void *)fn_tf_addr, fn_valid ? 1 : 0, res, switched);
}

static void hook_enemy_update(void *self, float dt) {
    void *win_scene = nullptr;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (g_pending_remote_win_result != 0) win_scene = g_active_pvp_scene;
    }
    if (win_scene) {
        RtCheckPendingRemoteWin(win_scene);
        return;
    }
    if (self) {
        bool is_rt = false;
        rt_pvp::InputData next_act;
        bool has_act = false;
        double now = CFAbsoluteTimeGetCurrent();
        {
            std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
            is_rt = rt_pvp::g_state.active;
            if (is_rt) {
                int32_t cur_state = *(int32_t *)((uint8_t *)self + 0xd8);
                int32_t deque_len = *(int32_t *)((uint8_t *)self + 0xc8);
                int32_t cur_turn = rt_pvp::g_state.turn_number;
                if (cur_state == 0 && deque_len == 0 && (now - rt_pvp::g_state.last_replay_ts) >= 0.08) {
                    if (!rt_pvp::g_state.remote_actions.empty() &&
                        rt_pvp::g_state.remote_actions.front().turn_no <= cur_turn) {
                        next_act = rt_pvp::g_state.remote_actions.front().pkt;
                        rt_pvp::g_state.remote_actions.pop_front();
                        rt_pvp::g_state.last_replay_ts = now;
                        has_act = true;
                    } else if (rt_pvp::g_state.remote_timed_out_turn >= cur_turn ||
                               (rt_pvp::g_state.remote_completed_turn >= cur_turn && rt_pvp::g_state.remote_actions.empty())) {
                        next_act.set_type(0x26);
                        rt_pvp::g_state.last_replay_ts = now;
                        has_act = true;
                    }
                }
            }
        }
        if (is_rt && has_act) {
            int32_t expected_seq = *(int32_t *)((uint8_t *)self + 0x80);
            int32_t act_type = next_act.type();
            next_act.raw[0x00] = 1;
            next_act.set_sender_id(expected_seq);
            JLog(@"RT_PVP replay type=0x%x exp_seq=%d seq=%d sender=%d x=%d y=%d tf=%d ch=%d sup=%d",
                 act_type, expected_seq, next_act.seq(), next_act.sender_id(), next_act.x(), next_act.y(),
                 (int)next_act.transform_idx(), (int)next_act.char_idx(), (int)next_act.support_idx());
            if (act_type == 0x19) {
                *(int32_t *)((uint8_t *)self + 0x80) = expected_seq + 1;
                RtPerformSide1Transform(self, next_act, "update");
            } else if (g_orig_enemy_on_data) {
                {
                    std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
                    rt_pvp::g_state.replaying_remote = true;
                }
                g_orig_enemy_on_data(self, next_act);
                {
                    std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
                    rt_pvp::g_state.replaying_remote = false;
                }
            }
        }
    }
    if (g_orig_enemy_update) g_orig_enemy_update(self, dt);
}

static void hook_enemy_end(void *self) {
    if (g_orig_enemy_end) g_orig_enemy_end(self);
}

static void hook_enemy_on_data(void *self, const rt_pvp::InputData &data) {
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active && !rt_pvp::g_state.replaying_remote) return;
    }
    if (g_orig_enemy_on_data) g_orig_enemy_on_data(self, data);
}

static void hook_enemy_on_data_thn(void *subobj, const rt_pvp::InputData &data) {
    hook_enemy_on_data((uint8_t *)subobj - 0x78, data);
}

static int hook_enemy_get_input_type(void *self) {
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) return 1;
    }
    return g_orig_enemy_get_input_type ? g_orig_enemy_get_input_type(self) : 3;
}

static void hook_enemy_start_input(void *self, int input_type) {
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active && input_type == 3) input_type = 1;
    }
    if (g_orig_enemy_start_input) g_orig_enemy_start_input(self, input_type);
}

static void hook_enemy_invoke_action(void *self, const rt_pvp::InputData &data) {
    bool is_rt = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_rt = rt_pvp::g_state.active;
    }
    if (is_rt) {
        int32_t t = data.type();
        if (t == 0x16) return;
        if (t == 0x19 && self) {
            RtPerformSide1Transform(self, data, "invoke");
            return;
        }
    }
    if (g_orig_enemy_invoke_action) g_orig_enemy_invoke_action(self, data);
}

static void hook_enemy_to_puzzle_input(void *self, void *ev) {
    int32_t saved_max_p = 0, saved_cur_p = 0;
    void *pm = nullptr;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) {
            void *pvp_node = RtGetPVPNode();
            pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
            if (pm) {
                saved_max_p = RtGetParamInt(pm, "max_action_count", 0);
                saved_cur_p = RtGetParamInt(pm, "current_action_count", 0);
            }
        }
    }
    if (g_orig_enemy_to_puzzle) g_orig_enemy_to_puzzle(self, ev);
    if (pm) {
        RtSetParamInt(pm, "max_action_count", saved_max_p);
        RtSetParamInt(pm, "current_action_count", saved_cur_p);
    }
}

static void RtOnActionEndFinished(void *self, bool from_no_next) {
    void *pvp_node = RtGetPVPNode();
    void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
    int32_t cur_side = pm ? RtGetParamInt(pm, "current_side", 0) : 0;
    bool is_rt = false;
    int32_t finished_turn = 1;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        is_rt = rt_pvp::g_state.active;
        finished_turn = rt_pvp::g_state.turn_number;
        if (!is_rt || finished_turn == g_last_completed_turn_hook) return;
        g_last_completed_turn_hook = finished_turn;
    }
    std::string local_hash = RtComputePostTurnHash(finished_turn, cur_side);
    if (cur_side == 0) {
        RtFlushLocalSkipOnce(self, finished_turn, local_hash);
    }
    std::string desync_msg;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (cur_side == 1) {
            while (!rt_pvp::g_state.remote_actions.empty() &&
                   rt_pvp::g_state.remote_actions.front().turn_no <= finished_turn) {
                rt_pvp::g_state.remote_actions.pop_front();
            }
            auto hit = rt_pvp::g_state.remote_turn_hashes.find(finished_turn);
            if (hit != rt_pvp::g_state.remote_turn_hashes.end()) {
                if (!hit->second.empty() && !local_hash.empty() && hit->second != local_hash) {
                    desync_msg = "DESYNC_HASH turn=" + std::to_string(finished_turn) +
                                 " remote=" + hit->second + " local=" + local_hash;
                } else if (!local_hash.empty()) {
                    JLog(@"RT_PVP HASH_OK turn=%d hash=%s", finished_turn, local_hash.c_str());
                }
                rt_pvp::g_state.remote_turn_hashes.erase(hit);
            }
        }
        if (rt_pvp::g_state.remote_timed_out_turn <= finished_turn) rt_pvp::g_state.remote_timed_out_turn = 0;
        if (rt_pvp::g_state.local_timed_out_turn <= finished_turn) rt_pvp::g_state.local_timed_out_turn = 0;
        rt_pvp::g_state.turn_number += 1;
        JLog(@"RT_PVP action_end finished_turn=%d side=%d no_next=%d hash=%s -> turn=%d",
             finished_turn, cur_side, from_no_next ? 1 : 0, local_hash.c_str(), rt_pvp::g_state.turn_number);
    }
    if (!desync_msg.empty()) {
        JLog(@"RT_PVP %s", desync_msg.c_str());
        [JumputiRtPvpHud sendDiagAsync:[NSString stringWithUTF8String:desync_msg.c_str()]];
    }
}

static bool hook_action_end_is_next(void *self) {
    return g_orig_action_end_is_next ? g_orig_action_end_is_next(self) : false;
}
static bool hook_party_end_is_next(void *self) {
    return g_orig_party_end_is_next ? g_orig_party_end_is_next(self) : false;
}
static bool hook_enemy_end_is_next(void *self) {
    return g_orig_enemy_end_is_next ? g_orig_enemy_end_is_next(self) : false;
}

static void hook_action_end_change_phase(void *self) {
    RtOnActionEndFinished(self, false);
    if (g_orig_action_end_change_phase) g_orig_action_end_change_phase(self);
}

static void *hook_create_ai_action_layer(int ai_type) {
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) {
            void *pvp_node = RtGetPVPNode();
            void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
            int32_t side = pm ? RtGetParamInt(pm, "current_side", 0) : 0;
            if (side == 1) return nullptr;
        }
    }
    return g_orig_create_ai_layer ? g_orig_create_ai_layer(ai_type) : nullptr;
}

static float hook_get_remaining_time(void *self) {
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active) return 10.0f;
    }
    return g_orig_get_remaining_time ? g_orig_get_remaining_time(self) : 30.0f;
}

static void RtCheckPendingRemoteWin(void *scene) {
    int32_t pending = 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        pending = g_pending_remote_win_result;
    }
    if (pending == 0) return;
    void **pbmgr = (void **)(yds_va::kDefaultMgrInstPtr + g_rt_slide);
    void *bmgr = pbmgr ? *pbmgr : nullptr;
    if (!bmgr) return;
    void *cur_state = *(void **)((uint8_t *)bmgr + 0x60);
    int32_t bstate = -1;
    {
        int32_t *pair_ptr = nullptr;
        auto fn_cur = (void (*)(int32_t **, void *))(yds_va::kDefaultMgrCurStateKey + g_rt_slide);
        fn_cur(&pair_ptr, bmgr);
        if (pair_ptr) {
            bstate = pair_ptr[0];
            ((void (*)(void *))(yds_va::kOperatorDelete + g_rt_slide))(pair_ptr);
        } else if (cur_state) {
            bstate = *(int32_t *)((uint8_t *)cur_state + 0x48);
        }
    }
    if (bstate == 0 || bstate == 1 || bstate == 6 || bstate == 7 ||
        bstate == 0x29 || bstate == 0x4e20 ||
        bstate == 0x4e2a || bstate == 0x4e2b || bstate == 0x4e2c ||
        bstate == 0x2718 || bstate == -1) {
        return;
    }
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (g_pending_remote_win_result == 0) return;
        pending = g_pending_remote_win_result;
        g_pending_remote_win_result = 0;
        g_forced_pvp_result = pending;
        g_suppress_complete_report = true;
        rt_pvp::g_state.active = false;
        rt_pvp::g_state.active_atomic.store(false, std::memory_order_release);
        rt_pvp::g_state.in_battle = false;
        rt_pvp::g_state.local_auto_enabled = false;
        rt_pvp::g_state.local_auto_atomic.store(false, std::memory_order_release);
        rt_pvp::g_state.poll_running = false;
        rt_pvp::g_state.local_timed_out_turn = 0;
        rt_pvp::g_state.remote_timed_out_turn = 0;
        rt_pvp::g_state.remote_completed_turn = 0;
        rt_pvp::g_state.local_timeout_cooldown = 0.0;
        rt_pvp::g_state.local_actions.clear();
        rt_pvp::g_state.remote_actions.clear();
        rt_pvp::g_state.remote_turn_hashes.clear();
        g_active_pvp_scene = nullptr;
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [JumputiRtPvpHud refreshTimerPill]; });

    void *pvp_node = RtGetPVPNode();
    void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
    if (pm) RtSetParamInt(pm, "pvp_result", pending);

    void *res_state = ((void *(*)(void *, int))(yds_va::kDefaultMgrGetState + g_rt_slide))(bmgr, 0x4e2a);
    void *transition = res_state ? *(void **)((uint8_t *)res_state + 0x40) : nullptr;
    if (transition) {
        // Construct 8-byte ResultMainPhase (vtable = kVtResultMainPhase) matching 0x100e73284
        void *new_phase = ((void *(*)(size_t))(yds_va::kOperatorNew + g_rt_slide))(8);
        if (new_phase) {
            *(uintptr_t *)new_phase = yds_va::kVtResultMainPhase + g_rt_slide;
            void *old_phase = *(void **)((uint8_t *)transition + 0x20);
            *(void **)((uint8_t *)transition + 0x20) = new_phase;
            if (old_phase && *(void ***)old_phase) {
                void **pvt = *(void ***)old_phase;
                ((void (*)(void *))pvt[1])(old_phase);
            }
        }
    }
    JLog(@"RT_PVP triggering survivor PVPResultState (0x4e2a) scene=%p bstate=0x%x res=%d trans=%p res_state=%p lock=%d",
         scene, bstate, pending, transition, res_state, *(int32_t *)((uint8_t *)bmgr + 0x70));
    if (res_state) {
        if (cur_state && *(void ***)cur_state) {
            void **cvt = *(void ***)cur_state;
            if (cvt[0x30 / 8]) ((void (*)(void *))cvt[0x30 / 8])(cur_state);
            *(int32_t *)((uint8_t *)cur_state + 8) = 4;
        }
        *(int32_t *)((uint8_t *)bmgr + 0x70) = 0;
        *(void **)((uint8_t *)bmgr + 0x68) = res_state;
        *(int32_t *)((uint8_t *)res_state + 8) = 0;
    }
}

static void hook_pvp_scene_update(void *self, float dt) {
    if (g_orig_pvp_scene_update) g_orig_pvp_scene_update(self, dt);
    RtCheckPendingRemoteWin(self);
}

static void hook_pvp_scene_update_10(void *subobj, float dt) {
    if (g_orig_pvp_scene_update_10) g_orig_pvp_scene_update_10(subobj, dt);
    RtCheckPendingRemoteWin((uint8_t *)subobj - 0x10);
}

static void hook_pvp_scene_update_20(void *subobj, float dt) {
    if (g_orig_pvp_scene_update_20) g_orig_pvp_scene_update_20(subobj, dt);
    RtCheckPendingRemoteWin((uint8_t *)subobj - 0x20);
}

static void hook_pvp_result_init(void *self) {
    int32_t forced = g_forced_pvp_result;
    if (forced == 1 || forced == 2) {
        using FnDynCast = void *(*)(const void *, const void *, const void *, ptrdiff_t);
        auto fn_dc = (FnDynCast)(yds_va::kDynamicCast + g_rt_slide);
        void *raw_party = ((void *(*)())(yds_va::kPartyNodeGet + g_rt_slide))();
        void *party_node = raw_party
            ? fn_dc(raw_party, (const void *)(yds_va::kTypeinfoFloorNode + g_rt_slide),
                    (const void *)(yds_va::kTypeinfoPartyNode + g_rt_slide), 0x80)
            : nullptr;
        void *raw_floor = ((void *(*)())(yds_va::kFloorNodeGet + g_rt_slide))();
        void *floor_node = raw_floor
            ? fn_dc(raw_floor, (const void *)(yds_va::kTypeinfoFloorNode + g_rt_slide),
                    (const void *)(yds_va::kTypeinfoBattleFloorNode + g_rt_slide), 0x88)
            : nullptr;
        if (party_node) {
            void *ppm = *(void **)((uint8_t *)party_node + 0x28);
            if (ppm) {
                RtSetParamInt(ppm, "dead_party", forced == 2 ? 1 : 0);
                if (forced == 2) RtSetParamInt(ppm, "hp", 0);
            }
        }
        if (floor_node) {
            void *fpm = *(void **)((uint8_t *)floor_node + 0x28);
            if (fpm) {
                RtSetParamInt(fpm, "dead_enemy", forced == 1 ? 1 : 0);
                if (forced == 1) RtSetParamInt(fpm, "hp", 0);
            }
        }
    }
    if (g_orig_pvp_result_init) g_orig_pvp_result_init(self);
    g_forced_pvp_result = 0;
}

static void hook_pvp_result_update(void *self, float dt) {
    uint8_t prev_flag = self ? *(uint8_t *)((uint8_t *)self + 0x65) : 1;
    if (g_orig_pvp_result_update) g_orig_pvp_result_update(self, dt);
    uint8_t now_flag = self ? *(uint8_t *)((uint8_t *)self + 0x65) : 0;
    if (prev_flag == 0 && now_flag != 0) {
        bool send_complete = false;
        bool clear_hud = false;
        int64_t winner_id = 0;
        {
            std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
            bool suppressed = g_suppress_complete_report;
            g_suppress_complete_report = false;
            g_pending_remote_win_result = 0;
            g_forced_pvp_result = 0;
            if (rt_pvp::g_state.active) {
                clear_hud = true;
                send_complete = !suppressed;
                g_rt_local_ended = true;
                void *pvp_node = RtGetPVPNode();
                void *pm = pvp_node ? *(void **)((uint8_t *)pvp_node + 0x28) : nullptr;
                int32_t res = pm ? RtGetParamInt(pm, "pvp_result", 0) : 0;
                if (res == 1 || res == 3) winner_id = rt_pvp::g_state.local_player_id;
                else if (res == 2 || res == 4) winner_id = rt_pvp::g_state.opponent_id;
                rt_pvp::g_state.active = false;
                rt_pvp::g_state.active_atomic.store(false, std::memory_order_release);
                rt_pvp::g_state.in_battle = false;
                rt_pvp::g_state.local_auto_enabled = false;
                rt_pvp::g_state.local_auto_atomic.store(false, std::memory_order_release);
                rt_pvp::g_state.poll_running = false;
                rt_pvp::g_state.local_actions.clear();
                rt_pvp::g_state.remote_actions.clear();
                rt_pvp::g_state.remote_turn_hashes.clear();
                g_active_pvp_scene = nullptr;
            }
        }
        if (send_complete) {
            [JumputiRtPvpHud sendBattleResultAsync:NO winnerId:winner_id];
        }
        if (clear_hud) {
            dispatch_async(dispatch_get_main_queue(), ^{ [JumputiRtPvpHud refreshTimerPill]; });
        }
    }
}

static void InstallRealtimePvpHooks(void) {
    if (!RtPvpEnabled() || g_rt_hooks_installed) return;
    g_rt_slide = _dyld_get_image_vmaddr_slide(0);

    // Non-virtual __TEXT cave + __DATA slot hooks (enabled by build_ios_ipa.py --rt-pvp-test)
    g_orig_setup_rival_data = (FnRivalSetupData)(yds_va::kOrigSetupRivalData + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotSetupRivalData, (void *)&hook_setup_rival_data);

    g_orig_setup_list_upd = (FnRivalSetupListUpd)(yds_va::kOrigSetupListUpdate + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotSetupListUpdate, (void *)&hook_setup_list_upd);

    g_orig_picker_on_start = (FnPickerOnStart)(yds_va::kOrigPickerOnStart + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotPickerOnStart, (void *)&hook_picker_on_start);

    g_orig_picker_battle_start = (FnPickerBattleStart)(yds_va::kOrigPickerBattleStart + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotPickerBattleStart, (void *)&hook_picker_battle_start);

    g_orig_rng_load = (FnRandomLoad)(yds_va::kOrigRandomLoad + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotRandomLoad, (void *)&hook_rng_load);

    g_orig_update_enemy_max = (FnUpdateEnemyMaxAct)(yds_va::kOrigUpdateEnemyMaxAct + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotUpdateEnemyMaxAct, (void *)&hook_update_enemy_max_action);

    g_orig_create_ai_layer = (FnCreateAIActionLayer)(yds_va::kOrigCreateAIAction + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotCreateAIAction, (void *)&hook_create_ai_action_layer);

    g_orig_get_remaining_time = (FnGetRemainingTime)(yds_va::kOrigGetRemainingTime + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotGetRemainingTime, (void *)&hook_get_remaining_time);

    g_orig_goto_battle = (FnGotoBattle)(yds_va::kOrigGotoBattle + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotGotoBattle, (void *)&hook_goto_battle);

    g_orig_convert_to_battle = (FnConvertToBattle)(yds_va::kOrigConvertToBattle + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotConvertToBattle, (void *)&hook_convert_to_battle);

    g_orig_update_first_side = (FnStateInit)(yds_va::kOrigUpdateFirstSide + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotUpdateFirstSide, (void *)&hook_update_first_side);

    g_orig_action_end_change_phase = (FnChangePhase)(yds_va::kOrigActionEndChangePhase + g_rt_slide);
    RtWriteDataSlot(yds_va::kSlotActionEndChangePhase, (void *)&hook_action_end_change_phase);

    // UI & Lobby Vtable hooks
    RtPatchVtableSlot(yds_va::kVtCCMenuItemSprite, 0x528, (void *)&hook_menu_item_activate, (void **)&g_orig_menu_item_activate);
    RtPatchVtableSlot(yds_va::kVtPvPTopView, 0x000, (void *)&hook_top_dtor, (void **)&g_orig_top_dtor);
    RtPatchVtableSlot(yds_va::kVtPvPTopView, 0x008, (void *)&hook_top_del_dtor, (void **)&g_orig_top_del_dtor);
    RtPatchVtableSlot(yds_va::kVtPvPTopView, 0x4f8, (void *)&hook_pvp_top_init, (void **)&g_orig_top_init);
    RtPatchVtableSlot(yds_va::kVtPvPTopView, 0x648, (void *)&hook_pvp_top_activated, (void **)&g_orig_top_activated);
    RtPatchVtableSlot(yds_va::kVtPvPTopView, 0x650, (void *)&hook_pvp_top_deactivated, (void **)&g_orig_top_deactivated);
    RtPatchVtableSlot(yds_va::kVtPvPTopView, 0x658, (void *)&hook_pvp_top_touch, (void **)&g_orig_top_touch);
    RtPatchVtableSlot(yds_va::kVtPvPTopView, 0x758, (void *)&hook_pvp_top_touch_318, (void **)&g_orig_top_touch_318);
    RtPatchVtableSlot(yds_va::kVtPvPTopView, 0x660, (void *)&hook_pvp_top_success, (void **)&g_orig_top_success);

    RtPatchVtableSlot(yds_va::kVtPvPSelectRivalView, 0x000, (void *)&hook_rival_dtor, (void **)&g_orig_rival_dtor);
    RtPatchVtableSlot(yds_va::kVtPvPSelectRivalView, 0x008, (void *)&hook_rival_del_dtor, (void **)&g_orig_rival_del_dtor);
    RtPatchVtableSlot(yds_va::kVtPvPSelectRivalView, 0x4f8, (void *)&hook_rival_init, (void **)&g_orig_rival_init);
    RtPatchVtableSlot(yds_va::kVtPvPSelectRivalView, 0x648, (void *)&hook_rival_setup_view, (void **)&g_orig_rival_setup_view);
    RtPatchVtableSlot(yds_va::kVtPvPSelectRivalView, 0x650, (void *)&hook_rival_exit_650, (void **)&g_orig_rival_exit_650);
    RtPatchVtableSlot(yds_va::kVtPvPSelectRivalView, 0x658, (void *)&hook_rival_touch, (void **)&g_orig_rival_touch);
    RtPatchVtableSlot(yds_va::kVtPvPSelectRivalView, 0x740, (void *)&hook_rival_touch_310, (void **)&g_orig_rival_touch_310);
    RtPatchVtableSlot(yds_va::kVtPvPSelectRivalView, 0x668, (void *)&hook_rival_activated, (void **)&g_orig_rival_activated);
    RtPatchVtableSlot(yds_va::kVtPvPSelectRivalView, 0x670, (void *)&hook_rival_deactivated, (void **)&g_orig_rival_deactivated);

    RtPatchVtableSlot(yds_va::kVtPvPTeamPickerView, 0x648, (void *)&hook_picker_touch, (void **)&g_orig_picker_touch);
    RtPatchVtableSlot(yds_va::kVtPvPTeamPickerTouch, 0x090, (void *)&hook_picker_touch_320, (void **)&g_orig_picker_touch_320);

    // Battle Vtable hooks
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase, 0x0f8, (void *)&hook_create_puzzle_layer, (void **)&g_orig_create_puzzle);
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase, 0x120, (void *)&hook_pvp_scene_update, (void **)&g_orig_pvp_scene_update);
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase1, 0x028, (void *)&hook_pvp_scene_update_10, (void **)&g_orig_pvp_scene_update_10);
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase2, 0x3d8, (void *)&hook_pvp_scene_update_20, (void **)&g_orig_pvp_scene_update_20);
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase, 0x1f0, (void *)&hook_pvp_get_skill_skip, (void **)&g_orig_get_skill_skip);
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase, 0x1f8, (void *)&hook_pvp_get_game_speed, (void **)&g_orig_get_game_speed);
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase, 0x230, (void *)&hook_pvp_auto_setting, (void **)&g_orig_get_auto_setting);
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase, 0x238, (void *)&hook_pvp_auto_perm, (void **)&g_orig_get_auto_perm);
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase, 0x2d0, (void *)&hook_giveup_battle, (void **)&g_orig_giveup_battle);
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase, 0x308, (void *)&hook_pvp_set_skill_skip, (void **)&g_orig_set_skill_skip);
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase, 0x310, (void *)&hook_pvp_set_game_speed, (void **)&g_orig_set_game_speed);
    RtPatchVtableSlot(yds_va::kVtPVPBattleSceneBase, 0x320, (void *)&hook_pvp_set_auto_setting, (void **)&g_orig_set_auto_setting);

    RtPatchVtableSlot(yds_va::kVtPVPBattleStartState, 0x040, (void *)&hook_pvp_battle_start_init, (void **)&g_orig_battle_start_init);
    RtPatchVtableSlot(yds_va::kVtPVPDecideFirstState, 0x040, (void *)&hook_decide_first_init, (void **)&g_orig_decide_first_init);
    RtPatchVtableSlot(yds_va::kVtPVPAbilitySkillState, 0x068, (void *)&hook_pvp_ability_setup_skills, (void **)&g_orig_ability_setup);

    RtPatchVtableSlot(yds_va::kVtPVPPlayerInputState, 0x040, (void *)&hook_player_init, (void **)&g_orig_player_init);
    RtPatchVtableSlot(yds_va::kVtPVPPlayerInputState, 0x048, (void *)&hook_player_update, (void **)&g_orig_player_update);
    RtPatchVtableSlot(yds_va::kVtPVPPlayerInputState, 0x050, (void *)&hook_player_end, (void **)&g_orig_player_end);
    RtPatchVtableSlot(yds_va::kVtPVPPlayerInputState, 0x0c0, (void *)&hook_player_on_data, (void **)&g_orig_player_on_data);
    RtPatchVtableSlot(yds_va::kVtPVPPlayerInputState, 0x270, (void *)&hook_player_on_data_thn, nullptr);
    RtPatchVtableSlot(yds_va::kVtPVPPlayerInputState, 0x0d8, (void *)&hook_player_start_cpu, (void **)&g_orig_player_start_cpu);

    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x040, (void *)&hook_enemy_init, (void **)&g_orig_enemy_init);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x048, (void *)&hook_enemy_update, (void **)&g_orig_enemy_update);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x050, (void *)&hook_enemy_end, (void **)&g_orig_enemy_end);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x0c0, (void *)&hook_enemy_on_data, (void **)&g_orig_enemy_on_data);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x278, (void *)&hook_enemy_on_data_thn, nullptr);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x0c8, (void *)&hook_enemy_invoke_action, (void **)&g_orig_enemy_invoke_action);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x0d0, (void *)&hook_enemy_init_cpu, (void **)&g_orig_enemy_init_cpu);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x0d8, (void *)&hook_enemy_start_cpu, (void **)&g_orig_enemy_start_cpu);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x100, (void *)&hook_enemy_update_auto, (void **)&g_orig_enemy_update_auto);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x110, (void *)&hook_enemy_get_input_type, (void **)&g_orig_enemy_get_input_type);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x118, (void *)&hook_enemy_start_input, (void **)&g_orig_enemy_start_input);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyInputState, 0x140, (void *)&hook_enemy_to_puzzle_input, (void **)&g_orig_enemy_to_puzzle);

    RtPatchVtableSlot(yds_va::kVtPVPActionEndState, 0x068, (void *)&hook_action_end_is_next, (void **)&g_orig_action_end_is_next);
    RtPatchVtableSlot(yds_va::kVtPVPPartyActionEndState, 0x068, (void *)&hook_party_end_is_next, (void **)&g_orig_party_end_is_next);
    RtPatchVtableSlot(yds_va::kVtPVPEnemyActionEndState, 0x068, (void *)&hook_enemy_end_is_next, (void **)&g_orig_enemy_end_is_next);
    RtPatchVtableSlot(yds_va::kVtPVPResultState, 0x040, (void *)&hook_pvp_result_init, (void **)&g_orig_pvp_result_init);
    RtPatchVtableSlot(yds_va::kVtPVPResultState, 0x048, (void *)&hook_pvp_result_update, (void **)&g_orig_pvp_result_update);

    g_rt_hooks_installed = true;
    JLog(@"RT_PVP iOS hooks installed successfully (slide=0x%lx origin=%@)", (long)g_rt_slide, RtPvpServerOrigin());
}

// =========================================================================
// HTTP Relay Helpers + JumputiRtPvpHud UIKit Overlay
// =========================================================================
static NSDictionary *RtHttpJsonSync(NSString *method, NSString *path, NSString *jsonBody, NSTimeInterval timeoutSec, NSInteger *outStatus) {
    NSString *urlStr = [RtPvpServerOrigin() stringByAppendingString:path];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) { if (outStatus) *outStatus = 0; return nil; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeoutSec];
    req.HTTPMethod = method;
    [req setValue:@"application/json; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"51" forHTTPHeaderField:@"X-Jumputi-App-Version"];
    [req setValue:@"1" forHTTPHeaderField:@"X-Jumputi-Internal"];
    NSString *did = [[NSUserDefaults standardUserDefaults] stringForKey:@"JumputiOnlineDeviceId"];
    NSString *dtok = [[NSUserDefaults standardUserDefaults] stringForKey:@"JumputiOnlineDeviceToken"];
    if (did.length > 0) [req setValue:did forHTTPHeaderField:@"X-Jumputi-Device-Id"];
    if (dtok.length > 0) [req setValue:dtok forHTTPHeaderField:@"X-Jumputi-Device-Token"];
    if (jsonBody.length > 0) {
        req.HTTPBody = [jsonBody dataUsingEncoding:NSUTF8StringEncoding];
    }

    static NSURLSession *sSess = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.HTTPMaximumConnectionsPerHost = 6;
        sSess = [NSURLSession sessionWithConfiguration:cfg];
    });
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSInteger status = 0;
    __block NSDictionary *res = nil;
    [[sSess dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if ([resp isKindOfClass:[NSHTTPURLResponse class]]) status = ((NSHTTPURLResponse *)resp).statusCode;
        if (data.length > 0) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) res = obj;
        }
        if (err) {
            JLog(@"RT_PVP_HTTP_ERR %@ %@ status=%ld err=%@", method, path, (long)status, err.localizedDescription);
        }
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSec * NSEC_PER_SEC)));
    if (outStatus) *outStatus = status;
    return res;
}

static void RtParseActionsLocked(NSArray *arr, int32_t eventTurn, std::deque<rt_pvp::QueuedRemoteAction> &dst) {
    if (![arr isKindOfClass:[NSArray class]]) return;
    for (id item in arr) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *d = (NSDictionary *)item;
        rt_pvp::InputData act;
        NSString *b64 = d[@"raw"];
        if ([b64 isKindOfClass:[NSString class]] && b64.length > 0) {
            NSData *raw = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
            if (raw.length == 64) {
                memcpy(act.raw, raw.bytes, 64);
                dst.push_back(rt_pvp::QueuedRemoteAction{ eventTurn, act });
                continue;
            }
        }
        act.set_type([d[@"type"] intValue]);
        act.set_val([d[@"val"] intValue]);
        act.set_sender_id([d[@"sender_id"] intValue]);
        act.set_x([d[@"x"] intValue]);
        act.set_y([d[@"y"] intValue]);
        act.set_char_idx((int8_t)[d[@"char_idx"] intValue]);
        act.set_support_idx((int8_t)[d[@"support_idx"] intValue]);
        act.set_transform_idx((int8_t)[d[@"transform_idx"] intValue]);
        act.set_target_idx((int8_t)[d[@"target_idx"] intValue]);
        dst.push_back(rt_pvp::QueuedRemoteAction{ eventTurn, act });
    }
}

static UIButton *gRtTopPill = nil;
static UIButton *gRtLobbyPill = nil;
static NSTimer *gRtLobbyTimer = nil;
static BOOL gRtLobbyPollInFlight = NO;
static NSInteger gRtLobbyCount = 0;
static UILabel *gRtTimerPill = nil;
static UIAlertController *gRtReadyAlert = nil;

static UIViewController *RtTopViewController(void) {
    UIWindow *win = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow) { win = w; break; }
    }
    if (!win) win = UIApplication.sharedApplication.windows.firstObject;
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

static void RtShowSimpleAlert(NSString *title, NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = RtTopViewController();
        if (!vc) return;
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [vc presentViewController:ac animated:YES completion:nil];
    });
}

@implementation JumputiRtPvpHud

+ (void)installInWindow:(UIWindow *)win {
    if (!RtPvpEnabled() || !win) return;
    UIView *host = win.rootViewController.view ?: win;
    if (!gRtTopPill) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(host.bounds.size.width - 78, 92, 68, 26);
        b.backgroundColor = [UIColor colorWithRed:0.10 green:0.13 blue:0.20 alpha:0.92];
        b.layer.cornerRadius = 13;
        b.layer.borderWidth = 1.2;
        b.layer.borderColor = [UIColor colorWithRed:0.96 green:0.75 blue:0.24 alpha:1.0].CGColor;
        [b setTitle:@"RT-PvP" forState:UIControlStateNormal];
        [b setTitleColor:[UIColor colorWithRed:0.96 green:0.75 blue:0.24 alpha:1.0] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:11];
        b.hidden = YES;
        [b addTarget:self action:@selector(onPillTapped) forControlEvents:UIControlEventTouchUpInside];
        [host addSubview:b];
        gRtTopPill = b;
    }
    if (!gRtTimerPill) {
        UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake((host.bounds.size.width - 220) * 0.5, 42, 220, 24)];
        lbl.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.86];
        lbl.textColor = [UIColor colorWithRed:0.96 green:0.82 blue:0.32 alpha:1.0];
        lbl.font = [UIFont boldSystemFontOfSize:12];
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.layer.cornerRadius = 12;
        lbl.layer.borderWidth = 1.0;
        lbl.layer.borderColor = [UIColor colorWithRed:0.96 green:0.75 blue:0.24 alpha:0.8].CGColor;
        lbl.layer.masksToBounds = YES;
        lbl.hidden = YES;
        [host addSubview:lbl];
        gRtTimerPill = lbl;
    }
    if (!gRtLobbyPill) {
        CGFloat x = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiRtPvpPillX"]
            ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiRtPvpPillX"] : 72.0;
        CGFloat y = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiRtPvpPillY"]
            ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiRtPvpPillY"] : 78.0;
        UIButton *lp = [UIButton buttonWithType:UIButtonTypeSystem];
        lp.frame = CGRectMake(x, y, 126, 26);
        lp.backgroundColor = [UIColor colorWithRed:0.06 green:0.10 blue:0.16 alpha:0.88];
        [lp setTitle:JSTR(@"対戦: 0", @"RT-PvP: 0") forState:UIControlStateNormal];
        [lp setTitleColor:[UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0] forState:UIControlStateNormal];
        lp.titleLabel.font = [UIFont boldSystemFontOfSize:11];
        lp.layer.cornerRadius = 13;
        lp.layer.borderWidth = 1.0;
        lp.layer.borderColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:0.95].CGColor;
        lp.hidden = YES;
        [lp addTarget:self action:@selector(onPillTapped) forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *lpan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onLobbyPillPan:)];
        [lp addGestureRecognizer:lpan];
        [host addSubview:lp];
        gRtLobbyPill = lp;

        [self refreshPublicLobbyCount];
        if (!gRtLobbyTimer) {
            gRtLobbyTimer = [NSTimer scheduledTimerWithTimeInterval:10.0 repeats:YES block:^(NSTimer *t) {
                if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
                    [self refreshPublicLobbyCount];
                }
            }];
        }
    }
}

+ (void)onLobbyPillPan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *sup = v.superview;
    if (!v || !sup) return;
    CGPoint delta = [pan translationInView:sup];
    [pan setTranslation:CGPointMake(0, 0) inView:sup];
    CGRect f = v.frame;
    f.origin.x = MAX(8.0, MIN(sup.bounds.size.width - f.size.width - 8.0, f.origin.x + delta.x));
    f.origin.y = MAX(32.0, MIN(sup.bounds.size.height - f.size.height - 20.0, f.origin.y + delta.y));
    v.frame = f;
    if (pan.state == UIGestureRecognizerStateEnded) {
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.x forKey:@"JumputiRtPvpPillX"];
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.y forKey:@"JumputiRtPvpPillY"];
    }
}

+ (void)updateLobbyPillUI {
    if (!gRtLobbyPill) return;
    bool busy = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        busy = rt_pvp::g_state.active || rt_pvp::g_state.in_battle;
    }
    if (gRtLobbyCount > 0 && !busy && !g_rt_lobby_browser_mode) {
        [gRtLobbyPill setTitle:[NSString stringWithFormat:JSTR(@"対戦: %ld件", @"RT-PvP: %ld OPEN"), (long)gRtLobbyCount] forState:UIControlStateNormal];
        gRtLobbyPill.hidden = NO;
    } else {
        gRtLobbyPill.hidden = YES;
    }
}

+ (void)refreshPublicLobbyCount {
    if (!RtPvpEnabled() || gRtLobbyPollInFlight) return;
    bool busy = false;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        busy = rt_pvp::g_state.active || rt_pvp::g_state.in_battle;
    }
    if (busy || g_rt_lobby_browser_mode) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gRtLobbyPill) gRtLobbyPill.hidden = YES;
        });
        return;
    }
    gRtLobbyPollInFlight = YES;
    int64_t pid = RtGetLocalPlayerId();
    NSString *urlStr = [NSString stringWithFormat:@"%@/online/rt_pvp/lobbies?player_id=%lld&include_self=false",
                        EffectiveGameOrigin(), pid];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) {
        gRtLobbyPollInFlight = NO;
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:6.0];
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger count = 0;
        BOOL ok = NO;
        if (!err && data) {
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([json isKindOfClass:[NSDictionary class]] && [json[@"ok"] boolValue]) {
                NSArray *lobbies = json[@"lobbies"];
                if ([lobbies isKindOfClass:[NSArray class]]) {
                    count = (NSInteger)lobbies.count;
                    ok = YES;
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            gRtLobbyPollInFlight = NO;
            if (ok) gRtLobbyCount = count;
            [self updateLobbyPillUI];
        });
    }] resume];
}

+ (void)installIfNeeded {
    if (!RtPvpEnabled()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = gLogWindow ?: UIApplication.sharedApplication.windows.firstObject;
        if (win) [self installInWindow:win];
    });
}

+ (void)onPillTapped {
    [self openLobbyBrowserFromNative];
}

+ (void)setTopButtonVisible:(BOOL)visible {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = gLogWindow ?: UIApplication.sharedApplication.windows.firstObject;
        if (win) [self installInWindow:win];
        if (gRtTopPill) gRtTopPill.hidden = !visible;
    });
}

+ (void)refreshTimerPill {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = gLogWindow ?: UIApplication.sharedApplication.windows.firstObject;
        if (win) [self installInWindow:win];
        bool in_battle = false;
        bool hosting_wait = false;
        int32_t rem = 10;
        int64_t act_pid = 0;
        int64_t my_pid = 0;
        std::string host_code;
        {
            std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
            in_battle = rt_pvp::g_state.active && rt_pvp::g_state.in_battle;
            hosting_wait = rt_pvp::g_state.active && !rt_pvp::g_state.in_battle &&
                           rt_pvp::g_state.is_host && !rt_pvp::g_state.both_ready &&
                           rt_pvp::g_state.opponent_id == 0 && !rt_pvp::g_state.room_code.empty();
            rem = rt_pvp::g_state.turn_remaining;
            act_pid = rt_pvp::g_state.active_player_id;
            my_pid = rt_pvp::g_state.local_player_id;
            host_code = rt_pvp::g_state.room_code;
        }
        if (!gRtTimerPill) return;
        if (!in_battle) {
            if (hosting_wait && g_rt_lobby_browser_mode) {
                gRtTimerPill.text = [NSString stringWithFormat:JSTR(@"ロビー待機中 #%s", @"HOSTING #%s (WAITING)"), host_code.c_str()];
                gRtTimerPill.textColor = [UIColor colorWithRed:0.96 green:0.82 blue:0.32 alpha:1.0];
                gRtTimerPill.hidden = NO;
            } else {
                gRtTimerPill.hidden = YES;
            }
            return;
        }
        BOOL myTurn = (act_pid == 0 || act_pid == my_pid);
        gRtTimerPill.text = [NSString stringWithFormat:@"%@: %ds", myTurn ? JSTR(@"自分のターン", @"YOUR TURN") : JSTR(@"相手ターン", @"OPPONENT"), (int)rem];
        gRtTimerPill.textColor = (rem <= 3 && myTurn)
            ? [UIColor colorWithRed:1.0 green:0.36 blue:0.36 alpha:1.0]
            : [UIColor colorWithRed:0.96 green:0.82 blue:0.32 alpha:1.0];
        gRtTimerPill.hidden = NO;
    });
}

static std::atomic<bool> g_rt_lobby_open_in_flight{false};

+ (void)openLobbyBrowserFromNative {
    if (g_active_rival_view && g_rt_lobby_browser_mode) {
        JLog(@"RT_PVP openLobbyBrowser ignored (already open %p)", g_active_rival_view);
        return;
    }
    bool expected = false;
    if (!g_rt_lobby_open_in_flight.compare_exchange_strong(expected, true)) {
        JLog(@"RT_PVP openLobbyBrowser ignored (in-flight)");
        return;
    }
    dispatch_async(RtLobbyNetQueue(), ^{
        [self refreshLobbyBrowserSyncAndUpdate];
        dispatch_async(dispatch_get_main_queue(), ^{
            g_rt_lobby_open_in_flight.store(false);
            if (g_active_rival_view && g_rt_lobby_browser_mode) return;
            if (!g_active_pvp_top_view) {
                // If user tapped RT-PvP from Menu Pill before visiting Duel, push PvPTopView first
                void *(*fn_top_create)() = (void *(*)())(0x100b839f0 + g_rt_slide);
                g_rt_lobby_auto_open_pending = true;
                void *tv = fn_top_create();
                if (tv) RtPushScene(tv);
                return;
            }
            RtPushLobbyBrowserOnMain();
        });
    });
}

+ (void)refreshLobbyBrowserSyncAndUpdate {
    int64_t pid = RtGetLocalPlayerId();
    NSString *path = [NSString stringWithFormat:@"/online/rt_pvp/lobbies?player_id=%lld&include_self=true", pid];
    NSInteger st = 0;
    NSDictionary *res = RtHttpJsonSync(@"GET", path, nil, 8.0, &st);
    if (!res || ![res[@"ok"] boolValue]) return;
    NSArray *arr = res[@"lobbies"];
    if (![arr isKindOfClass:[NSArray class]]) return;

    std::string active_host_code;
    NSDictionary *self_host_dict = nil;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.active && rt_pvp::g_state.is_host &&
            !rt_pvp::g_state.in_battle && !rt_pvp::g_state.both_ready &&
            rt_pvp::g_state.opponent_id == 0 && !rt_pvp::g_state.room_code.empty()) {
            active_host_code = rt_pvp::g_state.room_code;
            self_host_dict = g_self_host_lobby_dict;
        }
    }

    std::vector<LobbyCardEntry> next;
    bool found_self_room = false;
    for (id item in arr) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        LobbyCardEntry e = RtParseLobbyCard((NSDictionary *)item);
        if (!active_host_code.empty() && e.room_code == active_host_code) found_self_room = true;
        e.rival_model = RtCreateRivalModelFromLobbyDict((NSDictionary *)item);
        next.push_back(e);
    }
    if (!active_host_code.empty() && !found_self_room && [self_host_dict isKindOfClass:[NSDictionary class]]) {
        LobbyCardEntry se = RtParseLobbyCard(self_host_dict);
        se.is_self = true;
        se.rival_model = RtCreateRivalModelFromLobbyDict(self_host_dict);
        next.insert(next.begin(), se);
    }
    std::vector<LobbyCardEntry> old_entries;
    {
        std::lock_guard<std::mutex> lk(g_lobbies_mu);
        old_entries = std::move(g_rt_lobbies);
        g_rt_lobbies = std::move(next);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_active_rival_view && g_rt_lobby_browser_mode) {
            RtRebuildRivalModelsOnView(g_active_rival_view);
        }
        auto fn_rel = (void (*)(void *))(yds_va::kRefRelease + g_rt_slide);
        for (auto &oe : old_entries) {
            if (oe.rival_model) fn_rel(oe.rival_model);
        }
    });
}

+ (void)showCreateLobbyDialog {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = RtTopViewController();
        if (!vc) return;
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"リアルタイム対戦ルーム作成", @"Create RT-PvP Lobby")
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"公開ルーム (誰でも参加可)", @"Public Lobby (Open)") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self createLobbyWithVisibility:@"public"];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"プライベートルーム (4桁コード)", @"Private Room (4-Digit Code)") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self createLobbyWithVisibility:@"private"];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        [vc presentViewController:ac animated:YES completion:nil];
    });
}

+ (void)showServerUrlDialog {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = RtTopViewController();
        if (!vc) return;
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"PCサーバーURL", @"PC Server URL")
                                                                   message:[NSString stringWithFormat:@"Current: %@", RtPvpServerOrigin()]
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.text = RtPvpServerOrigin();
            tf.placeholder = @"http://127.0.0.1:18465";
            tf.keyboardType = UIKeyboardTypeURL;
            tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
            tf.autocorrectionType = UITextAutocorrectionTypeNo;
        }];
        [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"保存", @"Save") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSString *val = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if ([val hasPrefix:@"http://"] || [val hasPrefix:@"https://"]) {
                while ([val hasSuffix:@"/"]) val = [val substringToIndex:val.length - 1];
                [[NSUserDefaults standardUserDefaults] setObject:val forKey:@"JumputiRtPvpServerUrl"];
                [[NSUserDefaults standardUserDefaults] synchronize];
                RtShowSimpleAlert(@"PC Server URL", [NSString stringWithFormat:@"Saved:\n%@\n\nRestart the app if boot config needs to reload.", val]);
            }
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"デフォルトに戻す", @"Reset Default") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"JumputiRtPvpServerUrl"];
            [[NSUserDefaults standardUserDefaults] synchronize];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        [vc presentViewController:ac animated:YES completion:nil];
    });
}

+ (void)createLobbyWithVisibility:(NSString *)vis {
    dispatch_async(RtLobbyNetQueue(), ^{
        std::string prev_room;
        int64_t prev_pid = 0;
        {
            std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
            if (rt_pvp::g_state.active && rt_pvp::g_state.is_host &&
                !rt_pvp::g_state.in_battle && !rt_pvp::g_state.room_code.empty()) {
                prev_room = rt_pvp::g_state.room_code;
                prev_pid = rt_pvp::g_state.local_player_id;
                g_rt_local_ended = true;
                g_self_host_lobby_dict = nil;
                rt_pvp::g_state.reset_locked();
            }
        }
        if (!prev_room.empty()) {
            NSDictionary *fbody = @{ @"room_code": [NSString stringWithUTF8String:prev_room.c_str()] ?: @"", @"player_id": @(prev_pid) };
            NSData *fbd = [NSJSONSerialization dataWithJSONObject:fbody options:0 error:nil];
            RtHttpJsonSync(@"POST", @"/online/rt_pvp/forfeit", [[NSString alloc] initWithData:fbd encoding:NSUTF8StringEncoding], 5.0, nil);
        }
        int64_t pid = RtGetLocalPlayerId();
        std::string pname = RtGetLocalPlayerName();
        NSDictionary *body = @{
            @"player_id": @(pid),
            @"player_name": [NSString stringWithUTF8String:pname.c_str()] ?: @"Player",
            @"visibility": vis ?: @"public",
        };
        NSData *bd = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        NSString *bs = [[NSString alloc] initWithData:bd encoding:NSUTF8StringEncoding];
        NSInteger st = 0;
        NSDictionary *res = RtHttpJsonSync(@"POST", @"/online/rt_pvp/create", bs, 10.0, &st);
        if (!res || ![res[@"ok"] boolValue]) {
            RtShowSimpleAlert(@"RT-PvP", [NSString stringWithFormat:@"Create lobby failed (%ld)", (long)st]);
            return;
        }
        int64_t rpid = [res[@"resolved_player_id"] longLongValue];
        if (rpid <= 0) rpid = [res[@"host_player_id"] longLongValue];
        if (rpid > 0 && rpid < 1900000000LL) {
            gLocalPlayerId = rpid;
            [[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)rpid forKey:@"JumputiRtLastPid"];
        }
        NSString *code = res[@"room_code"] ?: @"";
        NSMutableDictionary *selfHostDict = nil;
        if ([res[@"host"] isKindOfClass:[NSDictionary class]]) {
            selfHostDict = [res[@"host"] mutableCopy];
            selfHostDict[@"room_code"] = code;
            selfHostDict[@"visibility"] = vis ?: @"public";
            selfHostDict[@"is_self"] = @YES;
        }
        {
            std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
            rt_pvp::g_state.reset_locked();
            g_rt_local_ended = false;
            g_rt_picker_ready_confirmed = false;
            g_pending_remote_win_result = 0;
            g_forced_pvp_result = 0;
            g_suppress_complete_report = false;
            g_latest_opp_dict = nil;
            g_self_host_lobby_dict = selfHostDict;
            g_rt_lobby_page = 0;
            rt_pvp::g_state.active = true;
            rt_pvp::g_state.active_atomic.store(true, std::memory_order_release);
            rt_pvp::g_state.is_host = true;
            rt_pvp::g_state.auto_allowed = true;
            rt_pvp::g_state.room_code = code.UTF8String ?: "";
            rt_pvp::g_state.visibility = vis.UTF8String ?: "public";
            rt_pvp::g_state.local_player_id = rpid > 0 ? rpid : pid;
            rt_pvp::g_state.local_player_name = pname;
        }
        [self startPollThreadIfNeeded];
        [self refreshLobbyBrowserSyncAndUpdate];
        [self refreshTimerPill];
        if ([vis isEqualToString:@"private"]) {
            RtShowSimpleAlert(JSTR(@"プライベートルーム作成", @"Private Room Created"),
                              [NSString stringWithFormat:JSTR(@"ルームコード: %@\nこの4桁コードを対戦相手に共有してください。", @"Room Code: %@\nShare this 4-digit code with your opponent!"), code]);
        }
    });
}

+ (void)showEnterCodeDialog {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = RtTopViewController();
        if (!vc) return;
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"4桁コードで参加", @"Join by 4-Digit Code")
                                                                   message:JSTR(@"対戦相手のルームコードを入力してください", @"Enter the host's 4-digit room code")
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = @"1234";
            tf.keyboardType = UIKeyboardTypeNumberPad;
        }];
        [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"参加", @"Join") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSString *code = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (code.length > 0) [self joinLobbyWithCode:code hostPlayerId:0];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        [vc presentViewController:ac animated:YES completion:nil];
    });
}

+ (void)joinLobbyWithCode:(NSString *)code hostPlayerId:(int64_t)hostPid {
    dispatch_async(RtLobbyNetQueue(), ^{
        std::string prev_room;
        int64_t prev_pid = 0;
        {
            std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
            if (rt_pvp::g_state.active && rt_pvp::g_state.is_host &&
                !rt_pvp::g_state.in_battle && !rt_pvp::g_state.room_code.empty()) {
                prev_room = rt_pvp::g_state.room_code;
                prev_pid = rt_pvp::g_state.local_player_id;
                g_rt_local_ended = true;
                g_self_host_lobby_dict = nil;
                rt_pvp::g_state.reset_locked();
            }
        }
        if (!prev_room.empty()) {
            NSDictionary *fbody = @{ @"room_code": [NSString stringWithUTF8String:prev_room.c_str()] ?: @"", @"player_id": @(prev_pid) };
            NSData *fbd = [NSJSONSerialization dataWithJSONObject:fbody options:0 error:nil];
            RtHttpJsonSync(@"POST", @"/online/rt_pvp/forfeit", [[NSString alloc] initWithData:fbd encoding:NSUTF8StringEncoding], 5.0, nil);
        }
        int64_t pid = RtGetLocalPlayerId();
        std::string pname = RtGetLocalPlayerName();
        NSMutableDictionary *body = [@{
            @"room_code": code ?: @"",
            @"player_id": @(pid),
            @"player_name": [NSString stringWithUTF8String:pname.c_str()] ?: @"Player",
        } mutableCopy];
        if (hostPid > 0) body[@"host_player_id"] = @(hostPid);
        NSData *bd = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        NSString *bs = [[NSString alloc] initWithData:bd encoding:NSUTF8StringEncoding];
        NSInteger st = 0;
        NSDictionary *res = RtHttpJsonSync(@"POST", @"/online/rt_pvp/join", bs, 10.0, &st);
        if (!res || ![res[@"ok"] boolValue]) {
            NSString *err = res[@"error"] ?: @"Join failed";
            RtShowSimpleAlert(@"RT-PvP", [NSString stringWithFormat:@"%@ (%ld)", err, (long)st]);
            return;
        }
        int64_t rpid = [res[@"resolved_player_id"] longLongValue];
        if (rpid > 0 && rpid < 1900000000LL) {
            gLocalPlayerId = rpid;
            [[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)rpid forKey:@"JumputiRtLastPid"];
        }
        NSDictionary *host = res[@"host"];
        int64_t oppId = [host[@"player_id"] longLongValue];
        NSString *oppName = host[@"player_name"] ?: @"Opponent";
        uint32_t seed = (uint32_t)[res[@"rng_seed"] unsignedLongValue];
        int64_t firstPid = [res[@"first_player_id"] longLongValue];
        {
            std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
            rt_pvp::g_state.reset_locked();
            g_rt_local_ended = false;
            g_rt_picker_ready_confirmed = false;
            g_pending_remote_win_result = 0;
            g_forced_pvp_result = 0;
            g_suppress_complete_report = false;
            g_latest_opp_dict = [host isKindOfClass:[NSDictionary class]] ? host : nil;
            rt_pvp::g_state.active = true;
            rt_pvp::g_state.active_atomic.store(true, std::memory_order_release);
            rt_pvp::g_state.is_host = false;
            rt_pvp::g_state.auto_allowed = true;
            rt_pvp::g_state.room_code = code.UTF8String ?: "";
            rt_pvp::g_state.local_player_id = rpid > 0 ? rpid : pid;
            rt_pvp::g_state.local_player_name = pname;
            rt_pvp::g_state.opponent_id = oppId;
            rt_pvp::g_state.opponent_name = oppName.UTF8String ?: "Opponent";
            rt_pvp::g_state.rng_seed = seed;
            rt_pvp::g_state.first_player_id = firstPid;
            rt_pvp::g_state.first_side = (firstPid == rt_pvp::g_state.local_player_id) ? 0 : 1;
            rt_pvp::g_state.active_player_id = firstPid;
        }
        [self startPollThreadIfNeeded];
        dispatch_async(dispatch_get_main_queue(), ^{
            void *oppModel = [host isKindOfClass:[NSDictionary class]] ? RtCreateRivalModelFromLobbyDictOnMain(host) : nullptr;
            if (oppModel) {
                RtSetSelectedLobbyRival(oppModel);
                ((void (*)(void *))(yds_va::kRefRelease + g_rt_slide))(oppModel);
            }
            RtLaunchTeamPicker();
        });
    });
}

+ (void)showReadyWaitOverlay {
    NSDictionary *teamSel = NSThread.isMainThread ? RtExtractPickerSelectionDict(g_active_picker_view) : nil;
    if (teamSel) {
        NSData *sd = [NSJSONSerialization dataWithJSONObject:teamSel options:0 error:nil];
        NSString *ss = sd ? [[NSString alloc] initWithData:sd encoding:NSUTF8StringEncoding] : @"";
        JLog(@"RT_PVP showReadyWaitOverlay picker=%p team_selection=%@", g_active_picker_view, ss);
    } else {
        JLog(@"RT_PVP showReadyWaitOverlay picker=%p team_selection=nil", g_active_picker_view);
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        std::string room;
        int64_t pid = 0;
        bool isHost = false;
        {
            std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
            room = rt_pvp::g_state.room_code;
            pid = rt_pvp::g_state.local_player_id;
            isHost = rt_pvp::g_state.is_host;
        }
        NSMutableDictionary *body = [@{
            @"room_code": [NSString stringWithUTF8String:room.c_str()] ?: @"",
            @"player_id": @(pid),
        } mutableCopy];
        if ([teamSel isKindOfClass:[NSDictionary class]]) {
            body[@"team_selection"] = teamSel;
        }
        NSData *bd = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        NSString *bs = [[NSString alloc] initWithData:bd encoding:NSUTF8StringEncoding];
        NSDictionary *res = RtHttpJsonSync(@"POST", @"/online/rt_pvp/ready", bs, 10.0, nil);
        if (res && [res[@"both_ready"] boolValue]) {
            NSDictionary *oppDict = isHost ? res[@"guest"] : res[@"host"];
            {
                std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
                rt_pvp::g_state.both_ready = true;
                if ([oppDict isKindOfClass:[NSDictionary class]]) g_latest_opp_dict = oppDict;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [self hideReadyWaitOverlay];
                RtProceedPickerAfterBothReady();
            });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            bool skip = false;
            {
                std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
                skip = !rt_pvp::g_state.active || rt_pvp::g_state.both_ready || rt_pvp::g_state.in_battle;
            }
            if (skip) return;
            UIViewController *vc = RtTopViewController();
            if (!vc) return;
            if (gRtReadyAlert) {
                [gRtReadyAlert dismissViewControllerAnimated:NO completion:nil];
                gRtReadyAlert = nil;
            }
            gRtReadyAlert = [UIAlertController alertControllerWithTitle:JSTR(@"対戦準備完了", @"Challenge Ready")
                                                                       message:JSTR(@"相手が「挑戦」を押すのを待っています...\n残り時間: 30秒", @"Waiting for opponent to press Challenge...\nTime left: 30s")
                                                                preferredStyle:UIAlertControllerStyleAlert];
            [gRtReadyAlert addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel Match") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
                gRtReadyAlert = nil;
                bool hadPicker = (g_active_picker_view != nullptr);
                NSString *rcStr = @"";
                int64_t forfeitPid = 0;
                {
                    std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
                    g_rt_local_ended = true;
                    rcStr = [NSString stringWithUTF8String:rt_pvp::g_state.room_code.c_str()] ?: @"";
                    forfeitPid = rt_pvp::g_state.local_player_id;
                }
                RtDismissPickerPreparingOverlay(g_active_picker_view);
                RtClearMatchKeepBrowser();
                [self cancelLobbyAsync:rcStr playerId:forfeitPid thenRefresh:YES];
                [self refreshTimerPill];
                if (hadPicker && g_rt_lobby_browser_mode && !RtIsTransitioning()) {
                    RtPopScene();
                }
            }]];
            [vc presentViewController:gRtReadyAlert animated:YES completion:nil];
        });
    });
}

+ (void)hideReadyWaitOverlay {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gRtReadyAlert) {
            UIAlertController *a = gRtReadyAlert;
            gRtReadyAlert = nil;
            [a dismissViewControllerAnimated:NO completion:nil];
        }
    });
}

+ (void)notifyBattleTurnReady:(int32_t)turnNumber {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        std::string room;
        int64_t pid = 0;
        {
            std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
            if (!rt_pvp::g_state.active) return;
            room = rt_pvp::g_state.room_code;
            pid = rt_pvp::g_state.local_player_id;
        }
        NSDictionary *body = @{
            @"room_code": [NSString stringWithUTF8String:room.c_str()] ?: @"",
            @"player_id": @(pid),
            @"turn_number": @(turnNumber),
        };
        NSData *bd = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        RtHttpJsonSync(@"POST", @"/online/rt_pvp/turn_ready", [[NSString alloc] initWithData:bd encoding:NSUTF8StringEncoding], 8.0, nil);
    });
}

+ (void)sendActionsBatchAsync:(NSString *)jsonBody {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        RtHttpJsonSync(@"POST", @"/online/rt_pvp/action", jsonBody, 8.0, nil);
    });
}

+ (void)sendBattleResultAsync:(BOOL)forfeit winnerId:(int64_t)winnerId {
    std::string room;
    int64_t pid = 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        room = rt_pvp::g_state.room_code;
        pid = rt_pvp::g_state.local_player_id;
        if (forfeit) {
            rt_pvp::g_state.active = false;
            rt_pvp::g_state.active_atomic.store(false, std::memory_order_release);
            rt_pvp::g_state.local_auto_enabled = false;
            rt_pvp::g_state.local_auto_atomic.store(false, std::memory_order_release);
            rt_pvp::g_state.poll_running = false;
        }
    }
    if (room.empty()) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *ep = forfeit ? @"/online/rt_pvp/forfeit" : @"/online/rt_pvp/complete";
        NSDictionary *body = forfeit
            ? @{ @"room_code": [NSString stringWithUTF8String:room.c_str()] ?: @"", @"player_id": @(pid) }
            : @{ @"room_code": [NSString stringWithUTF8String:room.c_str()] ?: @"", @"player_id": @(pid), @"winner_id": @(winnerId) };
        NSData *bd = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        RtHttpJsonSync(@"POST", ep, [[NSString alloc] initWithData:bd encoding:NSUTF8StringEncoding], 8.0, nil);
    });
}

+ (void)sendDiagAsync:(NSString *)msg {
    if (msg.length == 0) return;
    std::string room;
    int64_t pid = 0;
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        room = rt_pvp::g_state.room_code;
        pid = rt_pvp::g_state.local_player_id;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *body = @{
            @"room_code": [NSString stringWithUTF8String:room.c_str()] ?: @"",
            @"player_id": @(pid),
            @"msg": msg,
        };
        NSData *bd = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        RtHttpJsonSync(@"POST", @"/online/rt_pvp/diag", [[NSString alloc] initWithData:bd encoding:NSUTF8StringEncoding], 5.0, nil);
    });
}

+ (void)cancelLobbyAsync:(NSString *)roomCode playerId:(int64_t)pid thenRefresh:(BOOL)doRefresh {
    if (roomCode.length == 0) {
        if (doRefresh) {
            dispatch_async(RtLobbyNetQueue(), ^{ [self refreshLobbyBrowserSyncAndUpdate]; });
        }
        return;
    }
    dispatch_async(RtLobbyNetQueue(), ^{
        NSDictionary *body = @{
            @"room_code": roomCode,
            @"player_id": @(pid),
        };
        NSData *bd = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        NSInteger st = 0;
        RtHttpJsonSync(@"POST", @"/online/rt_pvp/forfeit", [[NSString alloc] initWithData:bd encoding:NSUTF8StringEncoding], 8.0, &st);
        JLog(@"RT_PVP cancelLobbyAsync(/forfeit) room=%@ pid=%lld status=%ld refresh=%d", roomCode, pid, (long)st, doRefresh ? 1 : 0);
        [self refreshTimerPill];
        if (doRefresh) {
            [self refreshLobbyBrowserSyncAndUpdate];
        }
    });
}

+ (void)startPollThreadIfNeeded {
    {
        std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
        if (rt_pvp::g_state.poll_running) return;
        rt_pvp::g_state.poll_running = true;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (true) {
            std::string room;
            int64_t pid = 0, last_ev = 0;
            int32_t turn = 1;
            bool wait_active = false, wait_ready = false;
            {
                std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
                if (!rt_pvp::g_state.active || !rt_pvp::g_state.poll_running) break;
                room = rt_pvp::g_state.room_code;
                pid = rt_pvp::g_state.local_player_id;
                last_ev = rt_pvp::g_state.last_event_id;
                turn = rt_pvp::g_state.turn_number;
                wait_active = (rt_pvp::g_state.is_host && rt_pvp::g_state.opponent_id == 0);
                wait_ready = (!wait_active && !rt_pvp::g_state.both_ready);
            }
            NSString *path = [NSString stringWithFormat:@"/online/rt_pvp/poll?room_code=%s&player_id=%lld&after_turn=%d&after_event=%lld&wait=4%s%s",
                              room.c_str(), pid, (int)turn, last_ev,
                              wait_active ? "&wait_active=1" : "",
                              wait_ready ? "&wait_ready=1" : ""];
            NSDictionary *res = RtHttpJsonSync(@"GET", path, nil, 8.0, nil);
            if (!res || ![res[@"ok"] boolValue]) {
                [NSThread sleepForTimeInterval:0.5];
                continue;
            }
            NSString *status = res[@"status"] ?: @"";
            BOOL bothReady = [res[@"both_ready"] boolValue];
            int32_t rrem = [res[@"ready_remaining"] intValue];
            int32_t trem = [res[@"turn_remaining"] intValue];
            int64_t apid = [res[@"active_player_id"] longLongValue];

            bool launchPickerHost = false;
            NSDictionary *hostJoinedGuest = nil;
            bool triggerBothReady = false;
            bool stale_room = false;
            {
                std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
                if (!rt_pvp::g_state.active || !rt_pvp::g_state.poll_running || rt_pvp::g_state.room_code != room) {
                    stale_room = true;
                } else {
                    rt_pvp::g_state.ready_remaining = rrem;
                    rt_pvp::g_state.turn_remaining = trem;
                    rt_pvp::g_state.active_player_id = apid;

                    if (rt_pvp::g_state.is_host && rt_pvp::g_state.opponent_id == 0 && [res[@"guest"] isKindOfClass:[NSDictionary class]]) {
                        NSDictionary *g = res[@"guest"];
                        rt_pvp::g_state.opponent_id = [g[@"player_id"] longLongValue];
                        rt_pvp::g_state.rng_seed = (uint32_t)[res[@"rng_seed"] unsignedLongValue];
                        rt_pvp::g_state.first_player_id = [res[@"first_player_id"] longLongValue];
                        rt_pvp::g_state.first_side = (rt_pvp::g_state.first_player_id == rt_pvp::g_state.local_player_id) ? 0 : 1;
                        g_latest_opp_dict = g;
                        g_self_host_lobby_dict = nil;
                        hostJoinedGuest = g;
                        launchPickerHost = true;
                    }
                    if (bothReady && !rt_pvp::g_state.both_ready) {
                        rt_pvp::g_state.both_ready = true;
                        NSDictionary *oppDict = rt_pvp::g_state.is_host ? res[@"guest"] : res[@"host"];
                        if ([oppDict isKindOfClass:[NSDictionary class]]) {
                            g_latest_opp_dict = oppDict;
                        }
                        triggerBothReady = true;
                        JLog(@"RT_PVP poll observed both_ready=true -> waking Challenge Ready");
                    }
                    NSArray *evs = res[@"events"];
                    if ([evs isKindOfClass:[NSArray class]]) {
                        for (id e in evs) {
                            if (![e isKindOfClass:[NSDictionary class]]) continue;
                            int64_t eid = [e[@"event_id"] longLongValue];
                            if (eid > rt_pvp::g_state.last_event_id) rt_pvp::g_state.last_event_id = eid;
                            int64_t epid = [e[@"player_id"] longLongValue];
                            int32_t evTurn = [e[@"turn_number"] intValue];
                            if (evTurn <= 0) evTurn = rt_pvp::g_state.turn_number;
                            BOOL timedOut = [e[@"timed_out"] boolValue];
                            if (timedOut) {
                                if (epid == rt_pvp::g_state.local_player_id) {
                                    if (evTurn > rt_pvp::g_state.local_timed_out_turn) {
                                        rt_pvp::g_state.local_timed_out_turn = evTurn;
                                    }
                                } else {
                                    if (evTurn > rt_pvp::g_state.remote_timed_out_turn) {
                                        rt_pvp::g_state.remote_timed_out_turn = evTurn;
                                    }
                                    if (evTurn > rt_pvp::g_state.remote_completed_turn) {
                                        rt_pvp::g_state.remote_completed_turn = evTurn;
                                    }
                                }
                            } else if (epid != rt_pvp::g_state.local_player_id) {
                                RtParseActionsLocked(e[@"actions"], evTurn, rt_pvp::g_state.remote_actions);
                                NSString *pth = e[@"post_turn_hash"];
                                if ([pth isKindOfClass:[NSString class]] && pth.length > 0 && pth.UTF8String) {
                                    rt_pvp::g_state.remote_turn_hashes[evTurn] = pth.UTF8String;
                                }
                                if ([e[@"turn_complete"] boolValue] && evTurn > rt_pvp::g_state.remote_completed_turn) {
                                    rt_pvp::g_state.remote_completed_turn = evTurn;
                                }
                            }
                        }
                    }
                }
            }
            if (stale_room) break;
            if (launchPickerHost) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self refreshTimerPill];
                    if (hostJoinedGuest) {
                        void *rm = RtCreateRivalModelFromLobbyDictOnMain(hostJoinedGuest);
                        if (rm) {
                            RtSetSelectedLobbyRival(rm);
                            ((void (*)(void *))(yds_va::kRefRelease + g_rt_slide))(rm);
                        }
                    }
                    [self hideReadyWaitOverlay];
                    RtLaunchTeamPicker();
                });
            } else if (triggerBothReady) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self hideReadyWaitOverlay];
                    RtProceedPickerAfterBothReady();
                });
            } else {
                NSString *curCode = nil;
                {
                    std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
                    curCode = [NSString stringWithUTF8String:rt_pvp::g_state.room_code.c_str()];
                }
                BOOL waitingJoin = [status isEqualToString:@"waiting"] || status.length == 0;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (gRtReadyAlert) {
                        if (waitingJoin) {
                            gRtReadyAlert.message = [NSString stringWithFormat:JSTR(@"ルームコード: %@\n対戦相手の参加を待っています...", @"Room Code: %@\nWaiting for challenger to join..."), curCode ?: @""];
                        } else {
                            gRtReadyAlert.message = [NSString stringWithFormat:JSTR(@"相手の準備を待っています... %d秒", @"Waiting for opponent... Time left: %ds"), (int)rrem];
                        }
                    }
                    [self refreshTimerPill];
                });
            }
            if ([status isEqualToString:@"completed"] || [status isEqualToString:@"forfeit"]) {
                NSString *reason = [res[@"reason"] isKindOfClass:[NSString class]] ? res[@"reason"] : @"";
                int64_t winnerId = [res[@"winner_id"] longLongValue];
                bool wasInBattle = false;
                bool localEnded = false;
                bool queueSurvivorWin = false;
                {
                    std::lock_guard<std::mutex> lk(rt_pvp::g_state.mu);
                    if (rt_pvp::g_state.room_code != room) {
                        localEnded = true;
                    } else {
                        wasInBattle = rt_pvp::g_state.in_battle;
                        localEnded = g_rt_local_ended;
                        rt_pvp::g_state.poll_running = false;
                        if (wasInBattle && !localEnded &&
                            ([reason isEqualToString:@"forfeit"] || [reason isEqualToString:@"disconnect"]) &&
                            winnerId == rt_pvp::g_state.local_player_id) {
                            g_pending_remote_win_result = 1;
                            queueSurvivorWin = true;
                            JLog(@"RT_PVP opponent forfeited/disconnected -> queued survivor win (0x4e2a)");
                        } else if (!wasInBattle) {
                            rt_pvp::g_state.reset_locked();
                            g_rt_picker_ready_confirmed = false;
                            g_picker_from_battle_start = false;
                            g_picker_pending_x1 = nullptr;
                            g_picker_pending_x2 = nullptr;
                            g_latest_opp_dict = nil;
                            g_self_host_lobby_dict = nil;
                        }
                    }
                }
                if (!queueSurvivorWin && !wasInBattle) {
                    NSString *timeoutMsg = [reason isEqualToString:@"ready_timeout"]
                        ? JSTR(@"準備時間切れ (30秒)。対戦をキャンセルしました。", @"Ready timer expired (30s). Match cancelled.")
                        : JSTR(@"相手がバトル開始前に退出しました。", @"Opponent left before battle started.");
                    std::string endedRoomCopy = room;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self hideReadyWaitOverlay];
                        RtPruneRoomFromLobbyCacheOnMain(endedRoomCopy);
                        if (g_active_picker_view) {
                            RtDismissPickerPreparingOverlay(g_active_picker_view);
                            RtClearMatchKeepBrowser();
                            if (g_rt_lobby_browser_mode) RtPopScene();
                            if (!localEnded) RtShowSimpleAlert(@"RT-PvP", timeoutMsg);
                        } else {
                            RtClearMatchKeepBrowser();
                            if (!localEnded && [reason isEqualToString:@"ready_timeout"]) {
                                RtShowSimpleAlert(@"RT-PvP", timeoutMsg);
                            }
                        }
                        [self refreshTimerPill];
                        if (g_rt_lobby_browser_mode) {
                            dispatch_async(RtLobbyNetQueue(), ^{ [self refreshLobbyBrowserSyncAndUpdate]; });
                        }
                    });
                }
                break;
            }
        }
    });
}

@end
