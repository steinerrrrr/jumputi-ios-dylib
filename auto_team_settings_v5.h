#pragma once
#include "auto_team_filters_v5.h"
#include <string>
#include <vector>
#include <cstdlib>
#include <cstdio>
#include <cerrno>

struct AutoTeamSettingsV5 {
    AutoTeamFilterV5 main{}, support{};
    bool linked = true;
    bool mono = false;
    bool auto_legend = true;
    int scope = 1;         // 1 = Editing Main, 2 = Editing Support
    int build_target = 0;  // 0 = Full Team, 1 = Supports Only (Keep Mains), 2 = Mains Only (Keep Supports)
    int sort_mode = 0;     // 0 = Native, 1 = Power, 2 = Luck, 3 = Buddy CD, 4 = Boss Counter
    int element = 0;       // 0 = All / Rec. Team, 1 = Red, 2 = Green, 3 = Blue, 4 = Yellow
};

inline std::string at_hex64(uint64_t v) {
    char buf[20];
    snprintf(buf, sizeof(buf), "%llx", (unsigned long long)v);
    return buf;
}

inline bool at_parse_hex64(const std::string& text, uint64_t& value) {
    if (text.empty() || text.size() > 16) return false;
    for (char c : text) {
        bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!ok) return false;
    }
    char* end = nullptr;
    errno = 0;
    auto res = strtoull(text.c_str(), &end, 16);
    if (errno || !end || *end) return false;
    value = res;
    return true;
}

inline std::vector<std::string> at_split_v5(const std::string& text, char sep) {
    std::vector<std::string> parts;
    size_t start = 0;
    for (size_t i = 0; i <= text.size(); ++i) {
        if (i == text.size() || text[i] == sep) {
            parts.push_back(text.substr(start, i - start));
            start = i + 1;
        }
    }
    return parts;
}

inline bool at_number_v5(const std::string& text, uint64_t& value) {
    if (text.empty()) return false;
    for (char c : text) if (c < '0' || c > '9') return false;
    char* end = nullptr;
    errno = 0;
    auto res = strtoull(text.c_str(), &end, 10);
    if (errno || !end || *end) return false;
    value = res;
    return true;
}

inline std::string at_encode_mech(const uint64_t bits[4]) {
    return at_hex64(bits[0]) + "." + at_hex64(bits[1]) + "." + at_hex64(bits[2]) + "." + at_hex64(bits[3]);
}

inline bool at_decode_mech(const std::string& text, uint64_t bits[4]) {
    auto p = at_split_v5(text, '.');
    if (p.size() != 4) return false;
    for (int i = 0; i < 4; ++i) {
        if (!at_parse_hex64(p[i], bits[i])) return false;
    }
    return true;
}

inline std::string at_encode_v5(const AutoTeamSettingsV5& s) {
    std::string out = "2;" +
        std::to_string(s.linked ? 1 : 0) + ";" +
        std::to_string(s.mono ? 1 : 0) + ";" +
        std::to_string(s.scope) + ";" +
        std::to_string(s.main.category_mask) + ";" +
        std::to_string(s.main.role_mask) + ";" +
        std::to_string(s.support.category_mask) + ";" +
        std::to_string(s.support.role_mask) + ";";
    for (unsigned i = 0; i < s.main.series_count; ++i) {
        if (i) out += ',';
        out += std::to_string(s.main.series_hashes[i]);
    }
    out += ';';
    for (unsigned i = 0; i < s.support.series_count; ++i) {
        if (i) out += ',';
        out += std::to_string(s.support.series_hashes[i]);
    }
    out += ';';
    out += std::to_string(s.build_target) + ";";
    out += std::to_string(s.sort_mode) + ";";
    out += std::to_string(s.main.mech_match_all ? 1 : 0) + ";";
    out += std::to_string(s.main.smart_slot_skills ? 1 : 0) + ";";
    out += std::to_string(s.support.mech_match_all ? 1 : 0) + ";";
    out += std::to_string(s.support.smart_slot_skills ? 1 : 0) + ";";
    out += at_encode_mech(s.main.mech_bits) + ";";
    out += at_encode_mech(s.support.mech_bits) + ";";
    out += std::to_string(s.auto_legend ? 1 : 0) + ";";
    out += std::to_string(s.element);
    return out;
}

inline bool at_decode_v5(const std::string& text, AutoTeamSettingsV5& output) {
    if (text.size() > 8192) return false;
    auto p = at_split_v5(text, ';');
    if (p.size() != 10 && p.size() != 18 && p.size() != 19 && p.size() != 20) return false;
    uint64_t n[8];
    for (int i = 0; i < 8; ++i) if (!at_number_v5(p[i], n[i])) return false;
    bool is_v1 = (p.size() == 10 && n[0] == 1);
    bool is_v2 = ((p.size() == 18 || p.size() == 19 || p.size() == 20) && n[0] == 2);
    if (!is_v1 && !is_v2) return false;
    if (n[1] > 1 || n[2] > 1 || (n[3] != 1 && n[3] != 2) || n[4] > 255 || n[5] > 31 || n[6] > 255 || n[7] > 31) return false;

    AutoTeamSettingsV5 s;
    auto_team_filter_clear_v5(&s.main);
    auto_team_filter_clear_v5(&s.support);
    s.linked = n[1] != 0;
    s.mono = n[2] != 0;
    s.scope = (int)n[3];
    s.main.category_mask = (uint32_t)n[4];
    s.main.role_mask = (uint32_t)n[5];
    s.support.category_mask = (uint32_t)n[6];
    s.support.role_mask = (uint32_t)n[7];

    AutoTeamFilterV5* filters[2] = {&s.main, &s.support};
    for (int k = 0; k < 2; ++k) {
        if (p[8 + k].empty()) continue;
        auto series = at_split_v5(p[8 + k], ',');
        if (series.size() > AT_MAX_SERIES) return false;
        for (const auto& part : series) {
            uint64_t hash;
            if (!at_number_v5(part, hash) || hash == 0 || auto_team_filter_has_series_v5(filters[k], hash)) return false;
            auto_team_filter_toggle_series_v5(filters[k], hash);
        }
    }

    if (is_v2) {
        uint64_t ex[6];
        for (int i = 0; i < 6; ++i) if (!at_number_v5(p[10 + i], ex[i])) return false;
        if (ex[0] > 2 || ex[1] > 4 || ex[2] > 1 || ex[3] > 1 || ex[4] > 1 || ex[5] > 1) return false;
        s.build_target = (int)ex[0];
        s.sort_mode = (int)ex[1];
        s.main.mech_match_all = (uint8_t)ex[2];
        s.main.smart_slot_skills = (uint8_t)ex[3];
        s.support.mech_match_all = (uint8_t)ex[4];
        s.support.smart_slot_skills = (uint8_t)ex[5];
        if (!at_decode_mech(p[16], s.main.mech_bits)) return false;
        if (!at_decode_mech(p[17], s.support.mech_bits)) return false;
        if (p.size() >= 19) {
            uint64_t al = 1;
            if (!at_number_v5(p[18], al) || al > 1) return false;
            s.auto_legend = al != 0;
        }
        if (p.size() >= 20) {
            uint64_t el = 0;
            if (!at_number_v5(p[19], el) || el > 4) return false;
            s.element = (int)el;
        }
    }

    if (s.linked) {
        s.support = s.main;
    }
    output = s;
    return true;
}
