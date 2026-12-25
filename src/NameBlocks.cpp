#include "NameBlocks.h"

#include <cstdio>
#include <cstring>
#include <fstream>
#include <sstream>

static const char *kNA = "N/A";

static std::string trim(const std::string &s) {
    size_t b = s.find_first_not_of(" \t\r\n");
    if (b == std::string::npos) return std::string();
    size_t e = s.find_last_not_of(" \t\r\n");
    return s.substr(b, e - b + 1);
}

void NameBlocks::init(const std::string &dir) {
    blocks_.clear();
    names_.clear();

    {
        std::ifstream ss(dir + "/UnicodeBlocks.csv");
        std::string line;
        while (std::getline(ss, line)) {
            std::stringstream ls(line);
            std::string a, b, c;
            if (std::getline(ls, a, ',') && std::getline(ls, b, ',') &&
                std::getline(ls, c)) {
                Block blk;
                blk.begin = (int)strtol(a.c_str(), nullptr, 16);
                blk.end = (int)strtol(b.c_str(), nullptr, 16);
                blk.name = trim(c);
                if (!blk.name.empty()) blocks_.push_back(blk);
            }
        }
    }
    {
        std::ifstream ss(dir + "/UnicodeData.ini");
        std::string line, section;
        std::map<std::string, std::string> *cur = nullptr;
        while (std::getline(ss, line)) {
            line = trim(line);
            if (line.empty() || line[0] == ';') continue;
            if (line.front() == '[' && line.back() == ']') {
                section = line.substr(1, line.size() - 2);
                cur = &names_[section];
                continue;
            }
            size_t eq = line.find('=');
            if (eq != std::string::npos && cur)
                (*cur)[line.substr(0, eq)] = line.substr(eq + 1);
        }
    }
}

std::string NameBlocks::findBlock(int codepoint) const {
    for (const Block &b : blocks_)
        if (codepoint >= b.begin && codepoint <= b.end) return b.name;
    return std::string();
}

void NameBlocks::getUnicodeBlockAndName(int codepoint, std::string &block,
                                        std::string &name) const {
    std::string blockName = findBlock(codepoint);
    if (blockName.empty()) {
        block = kNA;
        name = kNA;
        return;
    }
    block = blockName;

    char cp[10];
    snprintf(cp, sizeof(cp), (codepoint > 0xFFFF ? "%06x" : "%04x"),
             (unsigned)codepoint);

    std::string codeName = kNA;
    auto sec = names_.find(blockName);
    if (sec != names_.end()) {
        auto it = sec->second.find(cp);
        if (it != sec->second.end()) codeName = it->second;
    }
    // Same centering pad as Windows (24-wide, spaces on the left).
    if (codeName.length() < 24)
        codeName = std::string("            ").substr(0, (24 - codeName.length()) / 2) + codeName;
    name = codeName;
}
