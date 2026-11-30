// serialization 的 C++ 版本（Lua 5.4 扩展），格式与 serialization.lua 完全一致，可互相编解码。
// 只实现第一个参数：encode(data) / decode(str)，不支持 hook / ignoreUnknownType / interrupt。
//
// 构建：见 native/build.bat，产物 native/build/serialization_c.dll，用法 require 'serialization_c'

extern "C" {
#include "lua.h"
#include "lauxlib.h"
}

#include <cmath>
#include <cstdint>
#include <cstring>
#include <limits>
#include <memory>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace {

// ---------------- 标签（与 Lua 版一致） ----------------
constexpr char T_Number = 'N';   // 旧版本本地数字（仅解码兼容）
constexpr char T_Double = 'D';
constexpr char T_Float32 = 'f';
constexpr char T_NumZero = 'o';
constexpr char T_UInt8 = 'I';
constexpr char T_UInt16 = 'J';
constexpr char T_UInt24 = 'O';
constexpr char T_UInt32 = 'K';
constexpr char T_Int64 = 'L';
constexpr char T_Char1 = 'V';
constexpr char T_Char2 = 'W';
constexpr char T_Str8 = 'X';
constexpr char T_Str16 = 'Y';
constexpr char T_Str32 = 'Z';
constexpr char T_True = 'T';
constexpr char T_False = 'F';
constexpr char T_Nil = '!';
constexpr char T_ArrayB = '[';
constexpr char T_ArrayE = ']';
constexpr char T_IntArray = 'A';
constexpr char T_TableB = 'B';
constexpr char T_TableE = 'E';
constexpr char T_MixB = '{';
constexpr char T_MixE = '}';
constexpr char T_STableB = '<';
constexpr char T_Sep = '|';
constexpr char T_RTableB = '>';
constexpr char T_ArrayMark = '.';
constexpr char T_Ref = 'R';
constexpr char T_Custom = 'C';
constexpr char T_RowArray = 'P';

constexpr size_t kRefStrLen = 4;   // 字符串长度大于此值才做引用
constexpr lua_Integer kBlock = 256; // 打包分块
constexpr lua_Integer kRowArrayMin = 4;
constexpr lua_Integer kMaxShapeKeys = 8;
constexpr lua_Integer kWidthLimit[4] = { 256, 65536, 16777216, 4294967296LL };

#ifdef SERI_TRACE
#define TRACE_TOP(msg) std::fprintf(stderr, "[trace] %s top=%d\n", msg, lua_gettop(L))
#define TRACE_ROW(i, c, w, msg) std::fprintf(stderr, "[trace] row=%lld col=%d w=%d %s\n", (long long)(i), (int)(c), (int)(w), msg)
#else
#define TRACE_TOP(msg) ((void)0)
#define TRACE_ROW(i, c, w, msg) ((void)0)
#endif

void appendLE(std::string& out, uint64_t v, int n) {
    for (int i = 0; i < n; ++i) {
        out += static_cast<char>((v >> (i * 8)) & 0xff);
    }
}

void appendFloat32(std::string& out, float v) {
    uint32_t bits;
    std::memcpy(&bits, &v, 4);
    appendLE(out, bits, 4);
}

void appendDouble(std::string& out, double v) {
    uint64_t bits;
    std::memcpy(&bits, &v, 8);
    appendLE(out, bits, 8);
}

// ---------------- 形状 trie 的键 ----------------
enum class KTag : uint8_t { Str, Int, Num, Bool };

struct Key {
    KTag tag = KTag::Int;
    lua_Integer i = 0;
    double n = 0;
    bool b = false;
    std::string_view s;

    bool isInt() const { return tag == KTag::Int; }
    bool isNum() const { return tag == KTag::Num; }
    bool isStr() const { return tag == KTag::Str; }
};

struct KeyHash {
    size_t operator()(Key const& k) const noexcept {
        size_t h = static_cast<size_t>(k.tag) * 0x9e3779b97f4a7c15ULL;
        switch (k.tag) {
        case KTag::Str: h ^= std::hash<std::string_view>{}(k.s); break;
        case KTag::Int: h ^= std::hash<lua_Integer>{}(k.i); break;
        case KTag::Num: {
            uint64_t bits;
            std::memcpy(&bits, &k.n, 8);
            h ^= std::hash<uint64_t>{}(bits);
            break;
        }
        case KTag::Bool: h ^= std::hash<bool>{}(k.b); break;
        }
        return h;
    }
};

struct KeyEq {
    bool operator()(Key const& a, Key const& b) const noexcept {
        if (a.tag != b.tag) return false;
        switch (a.tag) {
        case KTag::Str: return a.s == b.s;
        case KTag::Int: return a.i == b.i;
        case KTag::Num: return a.n == b.n || (std::isnan(a.n) && std::isnan(b.n));
        case KTag::Bool: return a.b == b.b;
        }
        return false;
    }
};

Key keyAt(lua_State* L, int idx) {
    Key k;
    switch (lua_type(L, idx)) {
    case LUA_TSTRING: {
        size_t len = 0;
        const char* s = lua_tolstring(L, idx, &len);
        k.tag = KTag::Str;
        k.s = std::string_view(s, len);
        break;
    }
    case LUA_TNUMBER:
        if (lua_isinteger(L, idx)) {
            k.tag = KTag::Int;
            k.i = lua_tointeger(L, idx);
        } else {
            k.tag = KTag::Num;
            k.n = lua_tonumber(L, idx);
        }
        break;
    case LUA_TBOOLEAN:
        k.tag = KTag::Bool;
        k.b = lua_toboolean(L, idx) != 0;
        break;
    default:
        // 其他类型不会进到形状 trie 的键里（mix 路径不建 trie），给个占位
        k.tag = KTag::Num;
        k.n = std::numeric_limits<double>::quiet_NaN();
        break;
    }
    return k;
}

// 表键 k 是否等于整数 i（对应 Lua 里的 k == i）
bool keyEqualsInt(lua_State* L, int idx, lua_Integer i) {
    if (lua_type(L, idx) != LUA_TNUMBER) return false;
    if (lua_isinteger(L, idx)) return lua_tointeger(L, idx) == i;
    return lua_tonumber(L, idx) == static_cast<double>(i);
}

struct Node {
    std::unordered_map<Key, std::unique_ptr<Node>, KeyHash, KeyEq> ch;
    // ShapeRefid：已缓存的复用 token（RTableB + refid 的编码）
    bool tokenReady = false;
    std::string token;
    // ShapeRef / ShapeSample：1..8 个键的形状才记
    bool hasShape = false;
    lua_Integer shapeRef = 0;
    int sampleRef = LUA_NOREF;
    // 惰性键列表
    bool keysBuilt = false;
    std::vector<Key> keys;
    // 惰性列类型
    int kindsState = 0; // 0 未推导 1 可用 2 不可用
    std::vector<unsigned char> kinds;
    // 键 → 列下标
    bool keyIndexBuilt = false;
    std::unordered_map<Key, int, KeyHash, KeyEq> keyIndex;
};

// ---------------- 编码 ----------------
class Encoder {
public:
    explicit Encoder(lua_State* state) : L(state) {}

    ~Encoder() {
        // 释放样本表引用
        std::vector<Node*> stack;
        stack.push_back(&root_);
        while (!stack.empty()) {
            Node* n = stack.back();
            stack.pop_back();
            if (n->sampleRef != LUA_NOREF) {
                luaL_unref(L, LUA_REGISTRYINDEX, n->sampleRef);
                n->sampleRef = LUA_NOREF;
            }
            for (auto& kv : n->ch) {
                stack.push_back(kv.second.get());
            }
        }
    }

    std::string out;

    void encodeValue(int idx) {
        // 统一在入口/出口校验栈平衡，方便定位内部错误
        int topIn = lua_gettop(L);
        encodeValueInner(idx);
        if (lua_gettop(L) != topIn) {
            luaL_error(L, "内部错误：编码后栈失衡 %d -> %d", topIn, lua_gettop(L));
        }
    }

private:
    void encodeValueInner(int idx) {
        int t = lua_type(L, idx);
        if (t == LUA_TNUMBER) {
            encodeNumber(idx);
            return;
        }
        switch (t) {
        case LUA_TSTRING:
            encodeString(idx);
            return;
        case LUA_TBOOLEAN:
            out += (lua_toboolean(L, idx) ? T_True : T_False);
            return;
        case LUA_TNIL:
            out += T_Nil;
            return;
        case LUA_TTABLE:
            encodeTable(idx);
            return;
        default:
            luaL_error(L, "不支持的类型：%s", luaL_typename(L, idx));
        }
    }

private:
    lua_State* L;
    lua_Integer refid_ = 0;
    std::unordered_map<const void*, lua_Integer> tableRefs_;
    std::unordered_map<std::string_view, lua_Integer> stringRefs_;
    std::unordered_map<lua_Integer, std::string> numCache_;
    Node root_;

    // 写一个整数的 token（和 encode 中的整数分支一致）
    void putInteger(lua_Integer v) {
        if (v >= 0) {
            if (v < 10) {
                out += static_cast<char>('0' + v);
                return;
            }
            if (v < 65536) {
                auto it = numCache_.find(v);
                if (it == numCache_.end()) {
                    std::string s;
                    if (v < 256) {
                        s += T_UInt8;
                        s += static_cast<char>(v);
                    } else {
                        s += T_UInt16;
                        appendLE(s, static_cast<uint64_t>(v), 2);
                    }
                    it = numCache_.emplace(v, std::move(s)).first;
                }
                out += it->second;
                return;
            }
            if (v < (1 << 24)) {
                out += T_UInt24;
                appendLE(out, static_cast<uint64_t>(v), 3);
                return;
            }
            if (v < (1LL << 32)) {
                out += T_UInt32;
                appendLE(out, static_cast<uint64_t>(v), 4);
                return;
            }
        }
        out += T_Int64;
        appendLE(out, static_cast<uint64_t>(v), 8);
    }

    void encodeNumber(int idx) {
        if (lua_isinteger(L, idx)) {
            putInteger(lua_tointeger(L, idx));
            return;
        }
        double v = lua_tonumber(L, idx);
        if (v == 0.0) {
            out += T_NumZero;
            return;
        }
        float f = static_cast<float>(v);
        if (static_cast<double>(f) == v) {
            out += T_Float32;
            appendFloat32(out, f);
            return;
        }
        out += T_Double;
        appendDouble(out, v);
    }

    void encodeString(int idx) {
        size_t len = 0;
        const char* s = lua_tolstring(L, idx, &len);
        std::string_view view(s, len);
        if (len > kRefStrLen) {
            auto it = stringRefs_.find(view);
            if (it != stringRefs_.end()) {
                out += T_Ref;
                putInteger(it->second);
                return;
            }
        }
        if (len == 1) {
            out += T_Char1;
            out.append(s, 1);
        } else if (len == 2) {
            out += T_Char2;
            out.append(s, 2);
        } else if (len < 256) {
            out += T_Str8;
            out += static_cast<char>(len);
            out.append(s, len);
        } else if (len < 65536) {
            out += T_Str16;
            appendLE(out, len, 2);
            out.append(s, len);
        } else if (len < 4294967296ULL) {
            out += T_Str32;
            appendLE(out, len, 4);
            out.append(s, len);
        } else {
            luaL_error(L, "不支持这么长的字符串！");
        }
        if (len > kRefStrLen) {
            stringRefs_.emplace(view, ++refid_);
        }
    }

    struct Peek {
        bool allSimpleKey = true;
        bool hasArray = false;
        lua_Integer arrayLen = 0;
        lua_Integer nkeys = 0;
        Node* node = nullptr;
    };

    // 对应 Lua 的 peekTable：走一遍 trie，并判断数组/简易表/混合表
    Peek peekTable(int idx) {
        Peek pk;
        bool hasMax = true;
        lua_Integer maxInteger = luaL_len(L, idx);
        lua_Integer nkeys = 0;
        bool allSimpleKey = true;
        Node* node = (maxInteger == 0) ? &root_ : nullptr;

        // 形状已缓存时直接命中
        if (node) {
            Node* cached = node;
            bool hit = true;
            lua_pushnil(L);
            while (lua_next(L, idx)) {
                Key k = keyAt(L, -2);
                auto it = cached->ch.find(k);
                if (it == cached->ch.end()) {
                    lua_pop(L, 2); // value + key
                    hit = false;
                    break;
                }
                cached = it->second.get();
                lua_pop(L, 1); // value
            }
            if (hit && cached->tokenReady) {
                pk.allSimpleKey = true;
                pk.hasArray = false;
                pk.node = cached;
                return pk;
            }
        }

        if (maxInteger > 0) {
            lua_Integer i = 1;
            lua_pushnil(L);
            while (lua_next(L, idx)) {
                if (hasMax) ++nkeys;
                if (keyEqualsInt(L, -2, i)) {
                    ++i;
                } else {
                    Key k = keyAt(L, -2);
                    if (k.isInt()) {
                        if (k.i > 0) {
                            if (hasMax && k.i > maxInteger) maxInteger = k.i;
                        } else {
                            hasMax = false;
                        }
                    } else if (k.isNum() || k.isStr()) {
                        hasMax = false;
                    } else {
                        hasMax = false;
                        allSimpleKey = false;
                    }
                }
                lua_pop(L, 1);
            }
        } else {
            lua_pushnil(L);
            while (lua_next(L, idx)) {
                if (hasMax) ++nkeys;
                Key k = keyAt(L, -2);
                if (k.isInt()) {
                    if (k.i > 0) {
                        if (hasMax && k.i > maxInteger) maxInteger = k.i;
                    } else {
                        hasMax = false;
                    }
                } else if (k.isNum() || k.isStr()) {
                    hasMax = false;
                } else {
                    hasMax = false;
                    allSimpleKey = false;
                }
                if (node) {
                    auto it = node->ch.find(k);
                    node = (it == node->ch.end()) ? nullptr : it->second.get();
                }
                lua_pop(L, 1);
            }
        }

        pk.allSimpleKey = allSimpleKey;
        pk.node = (node && node->tokenReady) ? node : nullptr;
        if (hasMax && nkeys * 4 >= maxInteger) {
            pk.hasArray = true;
            pk.arrayLen = maxInteger;
            pk.nkeys = nkeys;
        }
        return pk;
    }

    // 稠密整数数组打包（对应 encodeIntArray）
    bool encodeIntArray(int idx, lua_Integer len) {
        lua_Integer mid = (len + 1) / 2;
        lua_Integer firstIdx[3] = { 1, mid, len };
        lua_Integer small = 0;
        lua_Integer sample[3];
        for (int n = 0; n < 3; ++n) {
            lua_rawgeti(L, idx, firstIdx[n]);
            if (!lua_isinteger(L, -1)) {
                lua_pop(L, 1);
                return false;
            }
            sample[n] = lua_tointeger(L, -1);
            lua_pop(L, 1);
            if (sample[n] >= 0 && sample[n] < 10) ++small;
        }
        if (small == 3) return false;

        int width = 1;
        int64_t oldSize = 2;
        for (lua_Integer i = 1; i <= len; ++i) {
            lua_rawgeti(L, idx, i);
            if (!lua_isinteger(L, -1)) {
                lua_pop(L, 1);
                return false;
            }
            lua_Integer v = lua_tointeger(L, -1);
            lua_pop(L, 1);
            int w;
            if (v < 0) {
                w = 5;
            } else if (v < 256) {
                w = 1;
            } else if (v < 65536) {
                w = 2;
            } else if (v < 16777216) {
                w = 3;
            } else if (v < 4294967296LL) {
                w = 4;
            } else {
                w = 5;
            }
            if (w > width) width = w;
            oldSize += (v >= 0 && v < 10) ? 1 : (w == 5 ? 9 : w + 1);
        }
        if (6 + len * (width == 5 ? 8 : width) >= oldSize) return false;

        out += T_IntArray;
        out += static_cast<char>(width);
        appendLE(out, static_cast<uint64_t>(len), 4);
        int bytes = (width == 5) ? 8 : width;
        for (lua_Integer i = 1; i <= len; i += kBlock) {
            lua_Integer n = len - i + 1;
            if (n > kBlock) n = kBlock;
            for (lua_Integer k = 0; k < n; ++k) {
                lua_rawgeti(L, idx, i + k);
                lua_Integer v = lua_tointeger(L, -1);
                lua_pop(L, 1);
                appendLE(out, static_cast<uint64_t>(v), bytes);
            }
        }
        return true;
    }

    // 形状的键列表（顺序与样本表的遍历顺序一致）
    void ensureKeys(Node* node) {
        if (node->keysBuilt) return;
        node->keysBuilt = true;
        if (node->sampleRef == LUA_NOREF) return;
        lua_rawgeti(L, LUA_REGISTRYINDEX, node->sampleRef);
        lua_pushnil(L);
        while (lua_next(L, -2)) {
            node->keys.push_back(keyAt(L, -2));
            lua_pop(L, 1);
        }
        lua_pop(L, 1);
    }

    // 从样本表推导每列类型：1..4=I1..I4 5=i8 6=f 7=d 8=bool 9=逐行编码
    void ensureKinds(Node* node) {
        if (node->kindsState != 0) return;
        node->kindsState = 2;
        if (node->sampleRef == LUA_NOREF || !node->keysBuilt) return;
        lua_rawgeti(L, LUA_REGISTRYINDEX, node->sampleRef);
        int sampleIdx = lua_gettop(L);
        node->kinds.clear();
        for (auto const& key : node->keys) {
            lua_Integer code = 9;
            bool pushed = false;
            switch (key.tag) {
            case KTag::Str:
                lua_pushlstring(L, key.s.data(), key.s.size());
                pushed = true;
                break;
            case KTag::Int:
                lua_pushinteger(L, key.i);
                pushed = true;
                break;
            case KTag::Num:
                lua_pushnumber(L, key.n);
                pushed = true;
                break;
            case KTag::Bool:
                lua_pushboolean(L, key.b);
                pushed = true;
                break;
            }
            if (pushed) {
                lua_rawget(L, sampleIdx);
                if (lua_isinteger(L, -1)) {
                    lua_Integer v = lua_tointeger(L, -1);
                    if (v < 0) {
                        code = 5;
                    } else if (v < 256) {
                        code = 1;
                    } else if (v < 65536) {
                        code = 2;
                    } else if (v < 16777216) {
                        code = 3;
                    } else if (v < 4294967296LL) {
                        code = 4;
                    } else {
                        code = 5;
                    }
                } else if (lua_type(L, -1) == LUA_TNUMBER) {
                    double v = lua_tonumber(L, -1);
                    float f = static_cast<float>(v);
                    code = (v == 0.0 || static_cast<double>(f) == v) ? 6 : 7;
                } else if (lua_type(L, -1) == LUA_TBOOLEAN) {
                    code = 8;
                } else {
                    code = 9;
                }
                lua_pop(L, 1);
            }
            node->kinds.push_back(static_cast<unsigned char>(code));
        }
        lua_pop(L, 1);
        node->kindsState = 1;
    }

    // 按列打包同形状行数组（对应 encodeRowArray）
    void encodeRowArray(int idx, lua_Integer from, lua_Integer to, lua_Integer& packed, bool& knownShape) {
        packed = 0;
        knownShape = true;

        lua_rawgeti(L, idx, from);
        if (!lua_istable(L, -1)) {
            lua_pop(L, 1);
            return;
        }
        int rowIdx = lua_gettop(L);
        Node* node = &root_;
        {
            lua_pushnil(L);
            while (lua_next(L, rowIdx)) {
                Key k = keyAt(L, -2);
                auto it = node->ch.find(k);
                if (it == node->ch.end()) {
                    lua_pop(L, 2); // value + key
                    node = nullptr;
                    break;
                }
                node = it->second.get();
                lua_pop(L, 1); // value
            }
        }
        lua_pop(L, 1); // row
        if (!node) {
            knownShape = false;
            return;
        }
        if (!node->hasShape) return;
        ensureKeys(node);
        lua_Integer nkeys = static_cast<lua_Integer>(node->keys.size());
        if (nkeys < 1 || nkeys > kMaxShapeKeys) return;
        ensureKinds(node);
        if (node->kindsState != 1 || static_cast<lua_Integer>(node->kinds.size()) != nkeys) return;

        std::vector<int> widths(node->kinds.begin(), node->kinds.end());

        if (!node->keyIndexBuilt) {
            node->keyIndexBuilt = true;
            for (int c = 0; c < nkeys; ++c) {
                node->keyIndex.emplace(node->keys[c], c);
            }
        }

        // 顺序校验，前面符合的连续行照常按列打包
        std::vector<std::vector<lua_Integer>> intCols(nkeys);
        std::vector<std::vector<double>> dblCols(nkeys);
        std::vector<std::vector<unsigned char>> boolCols(nkeys);
        std::vector<std::vector<int>> deferredCols(nkeys); // 存 registry ref（保持顺序）
        // 行级暂存：整行校验通过后才并入列，避免半行数据污染（Lua 版靠固定槽位天然规避）
        std::vector<lua_Integer> rowInt(nkeys, 0);
        std::vector<double> rowDbl(nkeys, 0);
        std::vector<unsigned char> rowBool(nkeys, 0);
        std::vector<int> rowDefer(nkeys, LUA_NOREF);
        lua_Integer last = from - 1;
        for (lua_Integer i = from; i <= to; ++i) {
            lua_rawgeti(L, idx, i);
            if (!lua_istable(L, -1)) {
                lua_pop(L, 1);
                break;
            }
            int rIdx = lua_gettop(L);
            bool ok = true;
            lua_Integer seen = 0;
            lua_Integer slot = i - from + 1;
            (void)slot;
            for (int c = 0; c < nkeys; ++c) {
                rowDefer[c] = LUA_NOREF;
            }
            lua_pushnil(L);
            while (lua_next(L, rIdx)) {
                Key k = keyAt(L, -2);
                auto it = node->keyIndex.find(k);
                if (it == node->keyIndex.end()) {
                    ok = false;
                    lua_pop(L, 2);
                    break;
                }
                int c = it->second;
                ++seen;
                int w = widths[c];
                if (w <= 5) {
                    if (!lua_isinteger(L, -1)) {
                        ok = false;
                    } else {
                        lua_Integer v = lua_tointeger(L, -1);
                        if (w != 5) {
                            if (v < 0) {
                                widths[c] = 5;
                            } else if (v >= kWidthLimit[w - 1]) {
                                if (v < 65536) {
                                    widths[c] = 2;
                                } else if (v < 16777216) {
                                    widths[c] = 3;
                                } else if (v < 4294967296LL) {
                                    widths[c] = 4;
                                } else {
                                    widths[c] = 5;
                                }
                            }
                        }
                        rowInt[c] = v;
                    }
                } else if (w <= 7) {
                    if (lua_type(L, -1) != LUA_TNUMBER || lua_isinteger(L, -1)) {
                        ok = false;
                    } else {
                        double v = lua_tonumber(L, -1);
                        if (w == 6 && v != 0.0) {
                            float f = static_cast<float>(v);
                            if (static_cast<double>(f) != v) widths[c] = 7;
                        }
                        rowDbl[c] = v;
                    }
                } else if (w == 8) {
                    if (lua_type(L, -1) != LUA_TBOOLEAN) {
                        ok = false;
                    } else {
                        rowBool[c] = lua_toboolean(L, -1) ? 1 : 0;
                    }
                } else {
                    // w == 9：逐行编码，值类型不限，先暂存引用
                    lua_pushvalue(L, -1);
                    rowDefer[c] = luaL_ref(L, LUA_REGISTRYINDEX);
                }
                if (!ok) {
                    lua_pop(L, 2); // value + key
                    TRACE_ROW(i, c, widths[c], "type mismatch");
                    break;
                }
                lua_pop(L, 1); // value
            }
            lua_pop(L, 1); // row
            if (!ok || seen != nkeys) {
                // 这一行不完整，丢掉暂存的引用
                for (int c = 0; c < nkeys; ++c) {
                    if (rowDefer[c] != LUA_NOREF) {
                        luaL_unref(L, LUA_REGISTRYINDEX, rowDefer[c]);
                        rowDefer[c] = LUA_NOREF;
                    }
                }
                break;
            }
            // 整行通过，按最终宽度并入各列
            for (int c = 0; c < nkeys; ++c) {
                int w = widths[c];
                if (w <= 5) {
                    intCols[c].push_back(rowInt[c]);
                } else if (w <= 7) {
                    dblCols[c].push_back(rowDbl[c]);
                } else if (w == 8) {
                    boolCols[c].push_back(rowBool[c]);
                } else {
                    deferredCols[c].push_back(rowDefer[c]);
                }
            }
            last = i;
        }

        lua_Integer len = last - from + 1;
        if (len == 0) {
            return;
        }
        if (len < kRowArrayMin) {
            // 不足最小块：这几行逐行编码
            for (lua_Integer i = from; i <= last; ++i) {
                lua_rawgeti(L, idx, i);
                encodeValue(lua_gettop(L));
                lua_pop(L, 1);
            }
            packed = len;
            return;
        }

        // 按行顺序登记 refid，和逐行编码保持一致
        for (lua_Integer i = from; i <= last; ++i) {
            lua_rawgeti(L, idx, i);
            const void* ptr = lua_topointer(L, -1);
            lua_pop(L, 1);
            tableRefs_.emplace(ptr, ++refid_);
        }

        out += T_RowArray;
        putInteger(node->shapeRef);
        putInteger(len);
        for (int c = 0; c < nkeys; ++c) {
            out += static_cast<char>(widths[c]);
        }
        for (int c = 0; c < nkeys; ++c) {
            int code = widths[c];
            if (code == 9) {
                for (int v : deferredCols[c]) {
                    lua_rawgeti(L, LUA_REGISTRYINDEX, v);
                    encodeValue(lua_gettop(L));
                    lua_pop(L, 1);
                    luaL_unref(L, LUA_REGISTRYINDEX, v);
                }
                deferredCols[c].clear();
            } else if (code == 8) {
                for (auto b : boolCols[c]) {
                    out += static_cast<char>(b);
                }
            } else if (code <= 4 || code == 5) {
                int bytes = (code == 5) ? 8 : code;
                size_t count = intCols[c].size();
                for (size_t k = 0; k < count; ++k) {
                    appendLE(out, static_cast<uint64_t>(intCols[c][k]), bytes);
                }
            } else {
                int bytes = (code == 6) ? 4 : 8;
                size_t count = dblCols[c].size();
                for (size_t k = 0; k < count; ++k) {
                    if (bytes == 4) {
                        appendFloat32(out, static_cast<float>(dblCols[c][k]));
                    } else {
                        appendDouble(out, dblCols[c][k]);
                    }
                }
            }
        }
        packed = len;
    }

    void encodeTable(int idx) {
#ifdef SERI_TRACE
        int topIn = lua_gettop(L);
        std::fprintf(stderr, "[table in] top=%d idx=%d\n", topIn, idx);
#endif
        const void* ptr = lua_topointer(L, idx);
        auto refIt = tableRefs_.find(ptr);
        if (refIt != tableRefs_.end()) {
            out += T_Ref;
            putInteger(refIt->second);
            return;
        }
        lua_Integer myRef = ++refid_;
        tableRefs_.emplace(ptr, myRef);

        Peek pk = peekTable(idx);
        TRACE_TOP("after peek");
        if (pk.hasArray) {
            lua_Integer n = pk.arrayLen;
            if (n == pk.nkeys && n >= kBlock && n <= 0xffffffffLL && encodeIntArray(idx, n)) {
                return;
            }
            out += T_ArrayB;
            lua_Integer i = 1;
            bool packable = true;
            int unknownStreak = 0;
            while (i <= n) {
                lua_Integer packed = 0;
                bool knownShape = true;
                if (packable) {
                    encodeRowArray(idx, i, n, packed, knownShape);
                }
                if (packed > 0) {
                    i += packed;
                    unknownStreak = 0;
                } else {
                    if (knownShape) {
                        packable = false;
                    } else if (++unknownStreak >= 4) {
                        packable = false;
                    }
                    lua_rawgeti(L, idx, i);
                    encodeValue(lua_gettop(L));
                    lua_pop(L, 1);
                    ++i;
                }
            }
            out += T_ArrayE;
            return;
        }

        if (pk.allSimpleKey) {
            if (pk.node) {
                if (!pk.node->tokenReady) {
                    std::string token;
                    token += T_RTableB;
                    std::string saved = std::move(out);
                    out.clear();
                    putInteger(pk.node->shapeRef);
                    pk.node->token = token + out;
                    out = std::move(saved);
                    pk.node->tokenReady = true;
                }
                out += pk.node->token;
            } else {
                out += T_STableB;
                Node* node = &root_;
                lua_Integer kn = 0;
                lua_Integer i = 1;
                lua_pushnil(L);
                while (lua_next(L, idx)) {
                    ++kn;
                    Key k = keyAt(L, -2);
                    if (keyEqualsInt(L, -2, i)) {
                        ++i;
                        out += T_ArrayMark;
                    } else {
                        encodeValue(lua_gettop(L) - 1);
                    }
                    auto it = node->ch.find(k);
                    if (it == node->ch.end()) {
                        auto child = std::make_unique<Node>();
                        Node* raw = child.get();
                        node->ch.emplace(k, std::move(child));
                        node = raw;
                    } else {
                        node = it->second.get();
                    }
                    lua_pop(L, 1);
                }
                out += T_Sep;
                TRACE_TOP("after keys");
                if (node->tokenReady) {
                    node->token.clear();
                }
                node->tokenReady = false; // 稍后由 putInteger(myRef) 缓存
                node->shapeRef = myRef;
                node->hasShape = false;
                node->sampleRef = LUA_NOREF;
                if (kn >= 1 && kn <= kMaxShapeKeys) {
                    node->hasShape = true;
                    node->shapeRef = myRef;
                    lua_pushvalue(L, idx);
                    node->sampleRef = luaL_ref(L, LUA_REGISTRYINDEX);
                }
                // 缓存 token（首次出现时就把 refid 拼好）
                {
                    std::string token;
                    token += T_RTableB;
                    std::string saved = std::move(out);
                    out.clear();
                    putInteger(myRef);
                    node->token = token + out;
                    out = std::move(saved);
                    node->tokenReady = true;
                }
            }

            lua_pushnil(L);
            while (lua_next(L, idx)) {
                encodeValue(lua_gettop(L));
                lua_pop(L, 1);
            }
            return;
        }

        out += T_MixB;
        lua_Integer i = 1;
        lua_pushnil(L);
        while (lua_next(L, idx)) {
            if (keyEqualsInt(L, -2, i)) {
                ++i;
                out += T_ArrayMark;
                encodeValue(lua_gettop(L));
            } else {
                encodeValue(lua_gettop(L) - 1);
                encodeValue(lua_gettop(L));
            }
            lua_pop(L, 1);
        }
        out += T_MixE;
    }
};
// ---------------- 解码 ----------------
// 列类型码的字节宽度（1..4 = I1..I4, 5 = i8, 6 = f, 7 = d, 8 = bool 用 I1）
inline int columnBytes(unsigned char code) {
    switch (code) {
    case 1: case 2: case 3: case 4: return code;
    case 5: return 8;
    case 6: return 4;
    case 7: return 8;
    default: return 1; // 8 = bool
    }
}

class Decoder {
public:
    Decoder(lua_State* state, const char* data, size_t len)
        : L(state), buf_(data), len_(len) {}

    // 解码前先把 refMap / simpleMap 两个表压到栈底，返回时把结果压栈
    void run() {
        lua_createtable(L, 0, 0);          // refMap
        refMapIdx_ = lua_gettop(L);
        lua_createtable(L, 0, 0);          // simpleMap
        simpleMapIdx_ = lua_gettop(L);
        decodeValue();
    }

private:
    lua_State* L;
    const char* buf_;
    size_t len_;
    size_t index_ = 1;   // 1 基，和 Lua 版一致
    lua_Integer ref_ = 0;
    int refMapIdx_ = 0;
    int simpleMapIdx_ = 0;

    unsigned char peekByte() {
        if (index_ > len_) luaL_error(L, "反序列化越界");
        return static_cast<unsigned char>(buf_[index_ - 1]);
    }

    unsigned char readByte() {
        unsigned char b = peekByte();
        ++index_;
        return b;
    }

    uint64_t readLE(int n) {
        uint64_t v = 0;
        for (int i = 0; i < n; ++i) {
            v |= static_cast<uint64_t>(readByte()) << (i * 8);
        }
        return v;
    }

    double readFloat32() {
        uint32_t bits = static_cast<uint32_t>(readLE(4));
        float f;
        std::memcpy(&f, &bits, 4);
        return static_cast<double>(f);
    }

    double readDouble() {
        uint64_t bits = readLE(8);
        double d;
        std::memcpy(&d, &bits, 8);
        return d;
    }

    std::string_view readString(size_t n) {
        if (index_ - 1 + n > len_) luaL_error(L, "反序列化越界");
        std::string_view view(buf_ + index_ - 1, n);
        index_ += n;
        return view;
    }

    void pushRefValue(lua_Integer id) {
        lua_rawgeti(L, refMapIdx_, id);
    }

    void registerRef() {
        // 栈顶是新值，登记为下一个 ref
        ++ref_;
        lua_pushvalue(L, -1);
        lua_rawseti(L, refMapIdx_, ref_);
    }

    lua_Integer decodeIntegerToken() {
        decodeValue();
        lua_Integer v = lua_tointeger(L, -1);
        lua_pop(L, 1);
        return v;
    }

    void expectTable(int idx, const char* what) {
        int top = lua_gettop(L);
        if (idx <= 0 || idx > top || lua_type(L, idx) != LUA_TTABLE) {
            luaL_error(L, "内部错误：%s 索引非法 idx=%d top=%d type=%s", what, idx, top,
                idx > 0 && idx <= top ? luaL_typename(L, idx) : "n/a");
        }
    }

    void decodeValue() {
        unsigned char by = readByte();
#ifdef SERI_TRACE_DEC
        std::fprintf(stderr, "[dec] @%zu tag=%d/%c top=%d\n", index_ - 1, (int)by,
            (by >= 32 && by < 127) ? (char)by : '.', lua_gettop(L));
        std::fflush(stderr);
#endif
        if (by >= '0' && by <= '9') {
            lua_pushinteger(L, by - '0');
            return;
        }
        switch (static_cast<char>(by)) {
        case T_Nil:
            lua_pushnil(L);
            return;
        case T_True:
            lua_pushboolean(L, 1);
            return;
        case T_False:
            lua_pushboolean(L, 0);
            return;
        case T_NumZero:
            lua_pushnumber(L, 0.0);
            return;
        case T_Number: {
            // '<n' 在 Lua 5.4 里是 float
            double v = readDouble();
            lua_pushnumber(L, v);
            return;
        }
        case T_Double:
            lua_pushnumber(L, readDouble());
            return;
        case T_Float32:
            lua_pushnumber(L, readFloat32());
            return;
        case T_UInt8:
            lua_pushinteger(L, static_cast<lua_Integer>(readLE(1)));
            return;
        case T_UInt16:
            lua_pushinteger(L, static_cast<lua_Integer>(readLE(2)));
            return;
        case T_UInt24:
            lua_pushinteger(L, static_cast<lua_Integer>(readLE(3)));
            return;
        case T_UInt32:
            lua_pushinteger(L, static_cast<lua_Integer>(readLE(4)));
            return;
        case T_Int64:
            lua_pushinteger(L, static_cast<lua_Integer>(readLE(8)));
            return;
        case T_Char1: {
            std::string_view s = readString(1);
            lua_pushlstring(L, s.data(), s.size());
            return;
        }
        case T_Char2: {
            std::string_view s = readString(2);
            lua_pushlstring(L, s.data(), s.size());
            return;
        }
        case T_Str8: {
            size_t n = static_cast<size_t>(readLE(1));
            std::string_view s = readString(n);
            lua_pushlstring(L, s.data(), s.size());
            if (n > kRefStrLen) registerRef();
            return;
        }
        case T_Str16: {
            size_t n = static_cast<size_t>(readLE(2));
            std::string_view s = readString(n);
            lua_pushlstring(L, s.data(), s.size());
            if (n > kRefStrLen) registerRef();
            return;
        }
        case T_Str32: {
            size_t n = static_cast<size_t>(readLE(4));
            std::string_view s = readString(n);
            lua_pushlstring(L, s.data(), s.size());
            if (n > kRefStrLen) registerRef();
            return;
        }
        case T_Ref: {
            lua_Integer id = decodeIntegerToken();
            pushRefValue(id);
            return;
        }
        case T_ArrayB:
            decodeArray();
            return;
        case T_IntArray:
            decodeIntArray();
            return;
        case T_MixB:
            decodeMix();
            return;
        case T_STableB:
            decodeSTable();
            return;
        case T_RTableB:
            decodeRTable();
            return;
        case T_TableB:
            decodeLegacyTable();
            return;
        case T_Custom:
            // 没有 hook 支持，和 Lua 版行为一致：报错
            luaL_error(L, "反序列化遇到自定义数据但未提供 hook");
            return;
        default:
            luaL_error(L, "反序列化遇到未知 tag：%d", static_cast<int>(by));
        }
    }

    void decodeIntArray() {
        int topIn = lua_gettop(L);
        decodeIntArrayBody();
        if (lua_gettop(L) != topIn + 1) {
            luaL_error(L, "内部错误：decodeIntArray 栈不平衡 %d -> %d", topIn, lua_gettop(L));
        }
    }

    void decodeIntArrayBody() {
        int width = static_cast<int>(readLE(1));
        lua_Integer len = safeCount(static_cast<lua_Integer>(readLE(4)), "intarray");
        lua_createtable(L, static_cast<int>(len), 0);
        registerRef();
        int tableIdx = lua_gettop(L);
        int bytes = (width == 5) ? 8 : width;
        for (lua_Integer i = 1; i <= len; ++i) {
            lua_Integer v;
            if (bytes == 8) {
                v = static_cast<lua_Integer>(readLE(8));
            } else {
                v = static_cast<lua_Integer>(readLE(bytes));
            }
            lua_pushinteger(L, v);
            lua_rawseti(L, tableIdx, i);
        }
    }

    void decodeArray() {
        int topIn = lua_gettop(L);
        decodeArrayBody();
        if (lua_gettop(L) != topIn + 1) {
            luaL_error(L, "内部错误：decodeArray 栈不平衡 %d -> %d", topIn, lua_gettop(L));
        }
    }

    void decodeArrayBody() {
        lua_createtable(L, 0, 0);
        registerRef();
        int tableIdx = lua_gettop(L);
        expectTable(tableIdx, "array");
        lua_Integer i = 0;
        while (true) {
            unsigned char by = peekByte();
            if (by == static_cast<unsigned char>(T_ArrayE)) {
                ++index_;
                break;
            }
            if (by == static_cast<unsigned char>(T_RowArray)) {
                ++index_;
                i = decodeRowArray(tableIdx, i);
                continue;
            }
            decodeValue();
            ++i;
            lua_rawseti(L, tableIdx, i);
        }
    }

    // 返回新的末尾下标
    // 防止解析错位导致超大分配
    lua_Integer safeCount(lua_Integer v, const char* what) {
        if (v < 0 || v > 100000000LL) {
            luaL_error(L, "内部错误：%s 数量异常 %lld（偏移 %zu）", what, (long long)v, index_);
        }
        return v;
    }

    lua_Integer decodeRowArray(int targetIdx, lua_Integer from) {
        int topIn = lua_gettop(L);
        lua_Integer ret = decodeRowArrayBody(targetIdx, from);
        if (lua_gettop(L) != topIn) {
            luaL_error(L, "内部错误：decodeRowArray 栈不平衡 %d -> %d", topIn, lua_gettop(L));
        }
        return ret;
    }

    lua_Integer decodeRowArrayBody(int targetIdx, lua_Integer from) {
        lua_Integer refid = decodeIntegerToken();
        lua_Integer count = safeCount(decodeIntegerToken(), "rowarray");
#ifdef SERI_TRACE_DEC
        std::fprintf(stderr, "[rowarray] @%zu refid=%lld count=%lld target=%d from=%lld top=%d\n",
            index_, (long long)refid, (long long)count, targetIdx, (long long)from, lua_gettop(L));
        std::fflush(stderr);
#endif
        lua_rawgeti(L, simpleMapIdx_, refid);
        int keysIdx = lua_gettop(L);
        expectTable(keysIdx, "rowarray keys");
        expectTable(targetIdx, "rowarray target");
        lua_Integer nkeys = static_cast<lua_Integer>(lua_rawlen(L, keysIdx));
        std::vector<unsigned char> codes(static_cast<size_t>(nkeys));
        for (lua_Integer c = 0; c < nkeys; ++c) {
            codes[static_cast<size_t>(c)] = readByte();
        }
        bool hasDeferred = false;
        for (auto code : codes) {
            if (code == 9) {
                hasDeferred = true;
                break;
            }
        }

        if (hasDeferred) {
            // 用一张 rows 表持有所有行，避免把上万个值压在 Lua 栈上
            lua_createtable(L, static_cast<int>(count), 0);
            int rowsIdx = lua_gettop(L);
            for (lua_Integer i = 0; i < count; ++i) {
                lua_createtable(L, 0, static_cast<int>(nkeys));
                registerRef();
                lua_rawseti(L, rowsIdx, i + 1); // rows[i+1] = row（弹出 row）
            }
            for (lua_Integer c = 0; c < nkeys; ++c) {
                unsigned char code = codes[static_cast<size_t>(c)];
                if (code == 9) {
                    // 逐行编码的列：按行顺序解出
                    for (lua_Integer i = 0; i < count; ++i) {
                        lua_rawgeti(L, rowsIdx, i + 1);  // row
                        lua_rawgeti(L, keysIdx, c + 1);  // key
                        decodeValue();                   // value
                        lua_rawset(L, -3);               // row[key] = value（弹出 key/value）
                        lua_pop(L, 1);                   // 弹出 row
                    }
                } else {
                    int bytes = columnBytes(code);
                    for (lua_Integer i = 0; i < count; ++i) {
                        lua_Integer v = static_cast<lua_Integer>(readLE(bytes));
                        lua_rawgeti(L, rowsIdx, i + 1);
                        lua_rawgeti(L, keysIdx, c + 1);
                        if (code == 8) {
                            lua_pushboolean(L, v == 1);
                        } else {
                            lua_pushinteger(L, v);
                        }
                        lua_rawset(L, -3);
                        lua_pop(L, 1); // row
                    }
                }
            }
            // 写回目标数组
            for (lua_Integer i = 0; i < count; ++i) {
                lua_rawgeti(L, rowsIdx, i + 1);
                lua_rawseti(L, targetIdx, from + i + 1);
            }
            lua_pop(L, 2); // keys + rows
            return from + count;
        }

        // 纯标量列：先解出各列，再建行
        std::vector<std::vector<lua_Integer>> intCols(static_cast<size_t>(nkeys));
        std::vector<std::vector<double>> dblCols(static_cast<size_t>(nkeys));
        for (lua_Integer c = 0; c < nkeys; ++c) {
            unsigned char code = codes[static_cast<size_t>(c)];
            if (code == 8 || code <= 5) {
                int bytes = columnBytes(code);
                auto& col = intCols[static_cast<size_t>(c)];
                col.resize(static_cast<size_t>(count));
                for (lua_Integer i = 0; i < count; ++i) {
                    col[static_cast<size_t>(i)] = static_cast<lua_Integer>(readLE(bytes));
                }
            } else {
                int bytes = (code == 6) ? 4 : 8;
                auto& col = dblCols[static_cast<size_t>(c)];
                col.resize(static_cast<size_t>(count));
                for (lua_Integer i = 0; i < count; ++i) {
                    col[static_cast<size_t>(i)] = (bytes == 4) ? readFloat32() : readDouble();
                }
            }
        }
        for (lua_Integer i = 0; i < count; ++i) {
            lua_createtable(L, 0, static_cast<int>(nkeys));
            for (lua_Integer c = 0; c < nkeys; ++c) {
                unsigned char code = codes[static_cast<size_t>(c)];
                lua_rawgeti(L, keysIdx, c + 1);
                if (code == 8) {
                    lua_pushboolean(L, intCols[static_cast<size_t>(c)][static_cast<size_t>(i)] == 1);
                } else if (code <= 5) {
                    lua_pushinteger(L, intCols[static_cast<size_t>(c)][static_cast<size_t>(i)]);
                } else {
                    lua_pushnumber(L, dblCols[static_cast<size_t>(c)][static_cast<size_t>(i)]);
                }
                lua_rawset(L, -3);
            }
            registerRef();
            lua_pushvalue(L, -1);
            lua_rawseti(L, targetIdx, from + i + 1);
            lua_pop(L, 1);
        }
        lua_pop(L, 1); // keys
        return from + count;
    }

    void decodeMix() {
        int topIn = lua_gettop(L);
        decodeMixBody();
        if (lua_gettop(L) != topIn + 1) {
            luaL_error(L, "内部错误：decodeMix 栈不平衡 %d -> %d", topIn, lua_gettop(L));
        }
    }

    void decodeMixBody() {
        lua_createtable(L, 0, 0);
        registerRef();
        int tableIdx = lua_gettop(L);
        lua_Integer i = 1;
        while (true) {
            unsigned char by = peekByte();
            if (by == static_cast<unsigned char>(T_MixE)) {
                ++index_;
                break;
            }
            if (by == static_cast<unsigned char>(T_ArrayMark)) {
                ++index_;
                decodeValue();
                lua_rawseti(L, tableIdx, i);
                ++i;
                continue;
            }
            decodeValue(); // key
            decodeValue(); // value
            lua_rawset(L, tableIdx);
        }
    }

    void decodeLegacyTable() {
        int topIn = lua_gettop(L);
        decodeLegacyTableBody();
        if (lua_gettop(L) != topIn + 1) {
            luaL_error(L, "内部错误：decodeLegacyTable 栈不平衡 %d -> %d", topIn, lua_gettop(L));
        }
    }

    void decodeLegacyTableBody() {
        lua_createtable(L, 0, 0);
        registerRef();
        int tableIdx = lua_gettop(L);
        while (true) {
            unsigned char by = peekByte();
            if (by == static_cast<unsigned char>(T_TableE)) {
                ++index_;
                break;
            }
            decodeValue();
            decodeValue();
            lua_rawset(L, tableIdx);
        }
    }

    void decodeSTable() {
        int topIn = lua_gettop(L);
        decodeSTableBody();
        if (lua_gettop(L) != topIn + 1) {
            luaL_error(L, "内部错误：decodeSTable 栈不平衡 %d -> %d", topIn, lua_gettop(L));
        }
    }

    void decodeSTableBody() {
        lua_createtable(L, 0, 0);
        registerRef();
        int tableIdx = lua_gettop(L);
        TRACE_TOP("STable: after create");
        lua_Integer myRef = ref_;
        // keys
        lua_createtable(L, 0, 0);
        int keysIdx = lua_gettop(L);
        lua_Integer i = 1;
        lua_Integer n = 0;
        while (true) {
            unsigned char by = peekByte();
            if (by == static_cast<unsigned char>(T_Sep)) {
                ++index_;
                break;
            }
            if (by == static_cast<unsigned char>(T_ArrayMark)) {
                ++index_;
                ++n;
                lua_pushinteger(L, i);
                lua_rawseti(L, keysIdx, n);
                ++i;
                continue;
            }
            decodeValue();
            ++n;
            lua_pushvalue(L, -1);
            lua_rawseti(L, keysIdx, n);
            lua_pop(L, 1);
        }
        // simpleMap[myRef] = keys
        lua_pushvalue(L, keysIdx);
        lua_rawseti(L, simpleMapIdx_, myRef);
        TRACE_TOP("STable: after keys");
        // 值
        for (lua_Integer k = 1; k <= n; ++k) {
            lua_rawgeti(L, keysIdx, k);
            decodeValue();
            lua_rawset(L, tableIdx);
        }
        TRACE_TOP("STable: after values");
        lua_pop(L, 1); // keys
    }

    void decodeRTable() {
        int topIn = lua_gettop(L);
        decodeRTableBody();
        if (lua_gettop(L) != topIn + 1) {
            luaL_error(L, "内部错误：decodeRTable 栈不平衡 %d -> %d", topIn, lua_gettop(L));
        }
    }

    void decodeRTableBody() {
        lua_Integer refid = decodeIntegerToken();
        lua_createtable(L, 0, 0);
        registerRef();
        int tableIdx = lua_gettop(L);
        lua_rawgeti(L, simpleMapIdx_, refid);
        int keysIdx = lua_gettop(L);
        lua_Integer n = static_cast<lua_Integer>(lua_rawlen(L, keysIdx));
        for (lua_Integer k = 1; k <= n; ++k) {
            lua_rawgeti(L, keysIdx, k);
            decodeValue();
            lua_rawset(L, tableIdx);
        }
        lua_pop(L, 1); // keys
    }
};

// ---------------- 对外接口 ----------------
int l_encode(lua_State* L) {
    if (lua_isnoneornil(L, 1)) {
        lua_pushliteral(L, "");
        return 1;
    }
    Encoder enc(L);
    lua_settop(L, 1);
    enc.encodeValue(1);
    lua_pushlstring(L, enc.out.data(), enc.out.size());
    return 1;
}

int l_decode(lua_State* L) {
    size_t len = 0;
    const char* s = luaL_checklstring(L, 1, &len);
    if (len == 0) {
        lua_pushnil(L);
        return 1;
    }
    Decoder dec(L, s, len);
    dec.run();
    // 结果在栈顶
    return 1;
}

const luaL_Reg kFuncs[] = {
    { "encode", l_encode },
    { "decode", l_decode },
    { nullptr, nullptr },
};
} // namespace

extern "C" __declspec(dllexport) int luaopen_serialization_c(lua_State* L) {
    luaL_newlib(L, kFuncs);
    lua_pushliteral(L, "1.5.0");
    lua_setfield(L, -2, "version");
    return 1;
}
