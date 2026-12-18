#pragma once
#include <stdint.h>

struct MonoCandidate {
    int64_t base;
    int color;
    int stage; // 0 same+preferences, 1 same, 2 other+preferences, 3 other
    int index;
};

// Slots use the native settingToParty order: main = support_index % 4.
// Complete each preference stage for ALL mains before relaxing the next stage.
inline int auto_team_mono(const MonoCandidate* candidates, int count,
                          const int64_t main_bases[4], const int main_colors[4],
                          int capacity, int output[12]) {
    if (capacity < 0) capacity = 0;
    if (capacity > 12) capacity = 12;
    int64_t used[16]; int used_count = 4;
    for (int i=0;i<4;++i) used[i]=main_bases[i];
    for (int i=0;i<12;++i) output[i]=-1;
    for (int stage=0;stage<4;++stage) {
        for (int slot=0;slot<capacity;++slot) {
            if (output[slot]>=0) continue;
            for (int n=0;n<count;++n) {
                const auto& c=candidates[n];
                if (c.stage!=stage || (stage<2 && c.color!=main_colors[slot%4])) continue;
                bool duplicate=false;
                for (int j=0;j<used_count;++j) if (used[j]==c.base) duplicate=true;
                if (duplicate) continue;
                output[slot]=c.index; used[used_count++]=c.base; break;
            }
        }
    }
    // Native support setters dereference every entry. If the entire eligible
    // collection is too small, compact vacancies rather than passing null units.
    int written=0;
    for (int i=0;i<capacity;++i) if (output[i]>=0) output[written++]=output[i];
    for (int i=written;i<12;++i) output[i]=-1;
    return written;
}
