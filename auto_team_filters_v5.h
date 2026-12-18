#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Category / Batch bitmask flags (Peerless -> Musou, Legend -> Densetsu in UI)
enum AutoTeamCategoryBitV5 : uint32_t {
    AT_CAT_LIMITED      = 1u << 0, // Commemorative (PremiumSS)
    AT_CAT_MUSOU        = 1u << 1, // Warrior (PremiumSSS / Musou)
    AT_CAT_DENSETSU     = 1u << 2, // Fabled (PremiumSSSL / Densetsu)
    AT_CAT_HERO         = 1u << 3, // Hero (PremiumN/W/S)
    AT_CAT_EVENT        = 1u << 4, // Event (Drop*)
    AT_CAT_SEASONAL     = 1u << 5, // Audited seasonal character_ids
    AT_CAT_STANDARD     = 1u << 6,
    AT_CAT_TRANSFORMING = 1u << 7,
};

// Role / Character Type bitmask flags
enum AutoTeamRoleBitV5 : uint32_t {
    AT_ROLE_ATTACK    = 1u << 0,
    AT_ROLE_BALANCE   = 1u << 1,
    AT_ROLE_HEAL      = 1u << 2,
    AT_ROLE_HP        = 1u << 3,
    AT_ROLE_TECHNICAL = 1u << 4,
};

// Build Target modes
enum AutoTeamBuildTargetV5 : int {
    AT_TARGET_FULL          = 0, // Rebuild Mains + Supports
    AT_TARGET_SUPPORTS_ONLY = 1, // Keep current 4 Mains, rebuild Supports only
    AT_TARGET_MAINS_ONLY    = 2, // Keep current Supports, rebuild Mains only
};

// Sort / Priority modes
enum AutoTeamSortModeV5 : int {
    AT_SORT_NATIVE       = 0, // Native Smart Rank
    AT_SORT_POWER        = 1, // Highest Power (Level + HP + ATK)
    AT_SORT_LUCK         = 2, // Highest Luck (Bug)
    AT_SORT_BUDDY_CD     = 3, // Shortest Buddy Skill Cooldown (Supports)
    AT_SORT_BOSS_COUNTER = 4, // Most Stage Boss Counters matched
};

static constexpr uint32_t AT_MAX_SERIES = 32;

struct AutoTeamFilterV5 {
    uint64_t series_hashes[AT_MAX_SERIES];
    uint32_t series_count;
    uint32_t category_mask;     // 0 = All categories
    uint32_t role_mask;         // 0 = All roles
    uint64_t mech_bits[4];      // 256-bit mask over all 232 official Moves & Traits
    uint8_t mech_match_all;     // 0 = ANY selected mechanic, 1 = ALL selected mechanics
    uint8_t smart_slot_skills;  // 1 = Ult+Passive for Main / Buddy Skill for Support, 0 = Any Skill
    uint8_t attribute;          // 0xff = All attributes
    uint8_t reserved;
};

struct AutoTeamUnitV5 {
    uint32_t stable_id;
    uint32_t base_unit_id;
    uint32_t char_id;
    uint64_t tribe_hash;
    uint64_t subtribe_hash;
    uint32_t category_mask;
    uint32_t role_mask;
    uint8_t attribute;
    uint8_t legal;
    uint8_t min_buddy_cd;
    uint8_t reserved;
};

uint64_t auto_team_fnv1a64(const char* s, uint32_t len);
void auto_team_filter_clear_v5(AutoTeamFilterV5* f);
int auto_team_filter_is_empty_v5(const AutoTeamFilterV5* f);
int auto_team_filter_has_mech_v5(const AutoTeamFilterV5* f);
int auto_team_filter_has_series_v5(const AutoTeamFilterV5* f, uint64_t h);
void auto_team_filter_toggle_series_v5(AutoTeamFilterV5* f, uint64_t h);
void auto_team_filter_toggle_mech_v5(AutoTeamFilterV5* f, uint32_t bit);

uint32_t auto_team_category_from_label(const char* label_cat, uint32_t char_id);
uint32_t auto_team_role_from_id_or_type(uint32_t char_id, const char* unit_type);
uint8_t auto_team_min_buddy_cd_v5(uint32_t char_id);
int auto_team_unit_matches_mech_v5(uint32_t char_id, const AutoTeamFilterV5* f, int is_support);
uint32_t auto_team_boss_counter_score_v5(uint32_t char_id, const uint64_t counter_bits[4], int is_support, int smart_slot);
int auto_team_matches_tribe_csv_v5(const AutoTeamFilterV5* f, const char* tribe, const char* subtribe);
int auto_team_matches_unit_v5(const AutoTeamUnitV5* u, const AutoTeamFilterV5* f, int is_support);

#ifdef __cplusplus
}
#endif
