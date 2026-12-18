#include "auto_team_filters_v5.h"
#include "category_ids_v4.inc"
#include "auto_team_mechanics_v5.inc"
#include <string.h>

extern "C" uint64_t auto_team_fnv1a64(const char* s, uint32_t len) {
    if (!s || len == 0) return 0;
    uint64_t h = 0xcbf29ce484222325ULL;
    for (uint32_t i = 0; i < len; ++i) {
        h ^= (uint8_t)s[i];
        h *= 0x100000001b3ULL;
    }
    return h;
}

extern "C" void auto_team_filter_clear_v5(AutoTeamFilterV5* f) {
    if (!f) return;
    memset(f, 0, sizeof(*f));
    f->smart_slot_skills = 1;
    f->attribute = 0xff;
}

extern "C" int auto_team_filter_has_mech_v5(const AutoTeamFilterV5* f) {
    if (!f) return 0;
    return (f->mech_bits[0] | f->mech_bits[1] | f->mech_bits[2] | f->mech_bits[3]) != 0;
}

extern "C" int auto_team_filter_is_empty_v5(const AutoTeamFilterV5* f) {
    if (!f) return 1;
    return f->series_count == 0 && f->category_mask == 0 && f->role_mask == 0 &&
           !auto_team_filter_has_mech_v5(f) && f->attribute == 0xff;
}

extern "C" int auto_team_filter_has_series_v5(const AutoTeamFilterV5* f, uint64_t h) {
    if (!f || h == 0) return 0;
    for (uint32_t i = 0; i < f->series_count; ++i) {
        if (f->series_hashes[i] == h) return 1;
    }
    return 0;
}

extern "C" void auto_team_filter_toggle_series_v5(AutoTeamFilterV5* f, uint64_t h) {
    if (!f || h == 0) return;
    for (uint32_t i = 0; i < f->series_count; ++i) {
        if (f->series_hashes[i] == h) {
            for (uint32_t j = i + 1; j < f->series_count; ++j) {
                f->series_hashes[j - 1] = f->series_hashes[j];
            }
            f->series_count--;
            return;
        }
    }
    if (f->series_count < AT_MAX_SERIES) {
        f->series_hashes[f->series_count++] = h;
    }
}

extern "C" void auto_team_filter_toggle_mech_v5(AutoTeamFilterV5* f, uint32_t bit) {
    if (!f || bit >= kMechCountV5) return;
    f->mech_bits[bit >> 6] ^= (1ULL << (bit & 63));
}

static uint32_t category_for_id(uint32_t char_id) {
    uint32_t lo = 0, hi = kCategoryIdCountV4;
    while (lo < hi) {
        uint32_t mid = lo + (hi - lo) / 2;
        const AutoTeamCategoryId& entry = kCategoryIdsV4[mid];
        if (entry.id == char_id) return entry.mask;
        if (entry.id < char_id) lo = mid + 1;
        else hi = mid;
    }
    return 0;
}

static const AutoTeamUnitV5Data* unit_data_for_id(uint32_t char_id) {
    uint32_t lo = 0, hi = kUnitV5Count;
    while (lo < hi) {
        uint32_t mid = lo + (hi - lo) / 2;
        const AutoTeamUnitV5Data& entry = kUnitV5Table[mid];
        if (entry.id == char_id) return &entry;
        if (entry.id < char_id) lo = mid + 1;
        else hi = mid;
    }
    return nullptr;
}

extern "C" uint32_t auto_team_category_from_label(const char* label_cat, uint32_t char_id) {
    uint32_t mask = category_for_id(char_id);
    if (label_cat) {
        if (strcmp(label_cat, "warrior") == 0) mask |= AT_CAT_MUSOU;
        else if (strcmp(label_cat, "fabled") == 0) mask |= AT_CAT_DENSETSU;
    }
    return mask;
}

extern "C" uint32_t auto_team_role_from_id_or_type(uint32_t char_id, const char* unit_type) {
    if (const AutoTeamUnitV5Data* d = unit_data_for_id(char_id)) {
        if (d->role_mask != 0) return d->role_mask;
    }
    if (!unit_type) return 0;
    if (strcmp(unit_type, "attack") == 0) return AT_ROLE_ATTACK;
    if (strcmp(unit_type, "balance") == 0) return AT_ROLE_BALANCE;
    if (strcmp(unit_type, "heal") == 0) return AT_ROLE_HEAL;
    if (strcmp(unit_type, "hp") == 0) return AT_ROLE_HP;
    if (strcmp(unit_type, "technical") == 0) return AT_ROLE_TECHNICAL;
    return 0;
}

extern "C" uint8_t auto_team_min_buddy_cd_v5(uint32_t char_id) {
    if (const AutoTeamUnitV5Data* d = unit_data_for_id(char_id)) return d->min_buddy_cd;
    return 99;
}

extern "C" int auto_team_unit_matches_mech_v5(uint32_t char_id, const AutoTeamFilterV5* f, int is_support) {
    if (!f || !auto_team_filter_has_mech_v5(f)) return 1;
    const AutoTeamUnitV5Data* d = unit_data_for_id(char_id);
    if (!d) return 0;

    uint64_t u_bits[4];
    if (f->smart_slot_skills) {
        const uint64_t* src = is_support ? d->sup_mech : d->main_mech;
        for (int i = 0; i < 4; ++i) u_bits[i] = src[i];
    } else {
        for (int i = 0; i < 4; ++i) u_bits[i] = d->main_mech[i] | d->sup_mech[i];
    }

    if (f->mech_match_all) {
        for (int i = 0; i < 4; ++i) {
            if ((u_bits[i] & f->mech_bits[i]) != f->mech_bits[i]) return 0;
        }
        return 1;
    } else {
        uint64_t hit = 0;
        for (int i = 0; i < 4; ++i) hit |= (u_bits[i] & f->mech_bits[i]);
        return hit != 0;
    }
}

extern "C" uint32_t auto_team_boss_counter_score_v5(uint32_t char_id, const uint64_t counter_bits[4], int is_support, int smart_slot) {
    if (!counter_bits) return 0;
    const AutoTeamUnitV5Data* d = unit_data_for_id(char_id);
    if (!d) return 0;
    uint32_t score = 0;
    for (int i = 0; i < 4; ++i) {
        uint64_t u = smart_slot ? (is_support ? d->sup_mech[i] : d->main_mech[i])
                                : (d->main_mech[i] | d->sup_mech[i]);
        score += (uint32_t)__builtin_popcountll(u & counter_bits[i]);
    }
    return score;
}

static int csv_matches_filter(const AutoTeamFilterV5* f, const char* s) {
    if (!s || !*s) return 0;
    uint32_t len = (uint32_t)strlen(s);
    if (auto_team_filter_has_series_v5(f, auto_team_fnv1a64(s, len))) return 1;
    uint32_t start = 0;
    for (uint32_t i = 0; i <= len; ++i) {
        if (i == len || s[i] == ',') {
            if (i > start) {
                uint64_t h = auto_team_fnv1a64(s + start, i - start);
                if (auto_team_filter_has_series_v5(f, h)) return 1;
            }
            start = i + 1;
        }
    }
    return 0;
}

extern "C" int auto_team_matches_tribe_csv_v5(const AutoTeamFilterV5* f, const char* tribe, const char* subtribe) {
    if (!f || f->series_count == 0) return 1;
    return csv_matches_filter(f, tribe) || csv_matches_filter(f, subtribe);
}

extern "C" int auto_team_matches_unit_v5(const AutoTeamUnitV5* u, const AutoTeamFilterV5* f, int is_support) {
    if (!u || !u->legal) return 0;
    if (!f) return 1;
    if (f->attribute != 0xff && u->attribute != f->attribute) return 0;
    if (f->series_count > 0) {
        if (!auto_team_filter_has_series_v5(f, u->tribe_hash) &&
            !auto_team_filter_has_series_v5(f, u->subtribe_hash)) {
            return 0;
        }
    }
    if (f->category_mask != 0 && (f->category_mask & u->category_mask) == 0) return 0;
    if (f->role_mask != 0 && (f->role_mask & u->role_mask) == 0) return 0;
    if (!auto_team_unit_matches_mech_v5(u->char_id, f, is_support)) return 0;
    return 1;
}
