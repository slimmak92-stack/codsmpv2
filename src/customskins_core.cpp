// customskins_core.cpp
// Build: Visual Studio, Release, **x86 (Win32)**, "Dynamic Library (.dll)"
// Output name: customskins_core.dll  ->  put in moonloader\lib\
// Target: GTA SA 1.0 US (addresses are the same ones your Lua script used).
//
// What it does: adds NEW model IDs (a skin pool and a toy pool, see below) and
// loads a DFF/TXD into each, so nothing vanilla is replaced.
// Lua then just calls setPlayerModel(id) (skins) or createObject(id, ...) (toys).

#include <windows.h>
#include <cstdint>
#include <cctype>
#include <cstdio>
#include <cstdarg>
#include <cstring>

// Unlimited skins AND toys: the engine only has a few FREE model ids, so instead of
// one id per item we keep small POOLS of ids and recycle them (least-recently-used
// first, never one the caller says is in use).
//   skins: ids 312..319   (ped models, worn by the player)
//   toys : ids 380..385   (373-399 are unused in vanilla; toys are created as objects)
// Toy ids are also CPedModelInfo entries, so keep TOY_COUNT small: the ped model
// store has limited room.
static const int SKIN_BASE  = 312, SKIN_COUNT = 8;
static const int TOY_BASE   = 380, TOY_COUNT  = 6;
static const int MAX_POOL   = 8;

// ---- engine function types ------------------------------------------------
typedef void* (__cdecl*  AddPedModel_t)(int);
typedef int   (__cdecl*  FindTxdSlot_t)(const char*);
typedef int   (__cdecl*  AddTxdSlot_t)(const char*);
typedef bool  (__cdecl*  LoadTxd_t)(int, const char*);
typedef void  (__cdecl*  TxdAddRef_t)(int);
typedef void  (__cdecl*  TxdRemoveTxd_t)(int);
typedef void  (__cdecl*  TxdSetCurrent_t)(int);
typedef void* (__cdecl*  RwStreamOpen_t)(int, int, const char*);
typedef bool  (__cdecl*  RwStreamFind_t)(void*, unsigned, unsigned*, unsigned*);
typedef void* (__cdecl*  RpClumpRead_t)(void*);
typedef bool  (__cdecl*  RwStreamClose_t)(void*, void*);
// thiscall emulated with fastcall (ecx = this, edx = dummy)
typedef void  (__fastcall* PedSetClump_t)(void*, void*, void*);

static AddPedModel_t   AddPedModel   = (AddPedModel_t)  0x4C67A0;
static FindTxdSlot_t   FindTxdSlot   = (FindTxdSlot_t)  0x731850;
static AddTxdSlot_t    AddTxdSlot    = (AddTxdSlot_t)   0x731C80;
static LoadTxd_t       LoadTxd       = (LoadTxd_t)      0x7320B0;
static TxdAddRef_t     TxdAddRef     = (TxdAddRef_t)    0x731A00;
static TxdRemoveTxd_t  TxdRemoveTxd  = (TxdRemoveTxd_t)0x731E90; // CTxdStore::RemoveTxd
static TxdSetCurrent_t TxdSetCurrent = (TxdSetCurrent_t)0x7319C0;
static RwStreamOpen_t  RwStreamOpen  = (RwStreamOpen_t) 0x7ECEF0;
static RwStreamFind_t  RwStreamFind  = (RwStreamFind_t) 0x7ED2D0;
static RpClumpRead_t   RpClumpRead   = (RpClumpRead_t)  0x74B420;
static RwStreamClose_t RwStreamClose = (RwStreamClose_t)0x7ECE20;
static PedSetClump_t   PedSetClump   = (PedSetClump_t)  0x4C7340;

static void** const MODEL_INFO_PTRS = (void**)0xA9B0C8; // CModelInfo::ms_modelInfoPtrs
static const uintptr_t STREAM_INFO  = 0x8E4CC0;         // CStreaming::ms_aInfoForModel (0x14 each)

enum { rwSTREAMFILENAME = 2, rwSTREAMREAD = 1, rwID_CLUMP = 0x10 };

// ---- error codes returned to Lua ------------------------------------------
enum {
    CS_OK            =  0,
    CS_ERR_ARGS      = -1,
    CS_ERR_NO_SLOTS  = -2,
    CS_ERR_TXD_SLOT  = -3,
    CS_ERR_TXD_LOAD  = -4,
    CS_ERR_ADDMODEL  = -5,
    CS_ERR_DFF_OPEN  = -6,
    CS_ERR_DFF_CLUMP = -7,
    CS_ERR_EXCEPTION = -8,
};


// Step log: opened/flushed/closed on every line so the LAST line survives a crash.
static void L(const char* fmt, ...)
{
    FILE* f = fopen("moonloader\\customskins_core.log", "a");
    if (!f) return;
    va_list ap; va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fflush(f); fclose(f);
}

struct Slot {
    bool               used;          // currently holds an item
    bool               modelCreated;  // AddPedModel already done for this id
    int                txdLoaded;     // txd currently loaded in txdSlot
    int                txdSlot;       // -1 until allocated
    char               key[64];       // lowercase name
    unsigned long long stamp;         // last-use counter (LRU)
};
struct Pool {
    int  base, count;
    const char* txdPrefix;
    int  keepInMemory;                // 1: tell the streamer never to remove these models
    Slot slots[MAX_POOL];
};
static Pool g_pools[2];
static unsigned long long g_tick = 0;
static bool g_init = false;

static void InitPools()
{
    if (g_init) return;
    g_init = true;
    g_pools[0].base = SKIN_BASE; g_pools[0].count = SKIN_COUNT; g_pools[0].txdPrefix = "cs_slot"; g_pools[0].keepInMemory = 0;
    g_pools[1].base = TOY_BASE;  g_pools[1].count = TOY_COUNT;  g_pools[1].txdPrefix = "cs_toy";  g_pools[1].keepInMemory = 1;
    for (int p = 0; p < 2; ++p)
        for (int i = 0; i < MAX_POOL; ++i) {
            Slot& sl = g_pools[p].slots[i];
            sl.used = false; sl.modelCreated = false; sl.txdLoaded = 0;
            sl.txdSlot = -1; sl.key[0] = 0; sl.stamp = 0;
        }
}

// Kept free of C++ objects so __try is allowed.
// Fills model id `id` with the given dff/txd. If *modelCreated is set, the model
// info already exists and its old clump is released first (slot recycling).
static int LoadIntoModel(int id, const char* dff, const char* txd,
                         const char* slotName, int basePlayerModel,
                         int* modelCreated, int* txdLoaded, int* txdSlotIO,
                         int keepInMemory)
{
    __try {
        int slot = *txdSlotIO;
        if (slot < 0) {
            L("[%d] FindTxdSlot(%s)", id, slotName);
            slot = FindTxdSlot(slotName);
            if (slot == -1) slot = AddTxdSlot(slotName);
            if (slot < 0) return CS_ERR_TXD_SLOT;
            *txdSlotIO = slot;
        }

        uint8_t* info = nullptr;
        if (*modelCreated) {
            // recycling: drop the previous clump (CClumpModelInfo::DeleteRwObject,
            // vtable slot 8) BEFORE destroying its txd. Safe if there is no clump.
            info = (uint8_t*)MODEL_INFO_PTRS[id];
            if (!info) return CS_ERR_ADDMODEL;
            L("[%d] recycle: DeleteRwObject", id);
            void** vtbl = *(void***)info;
            ((void(__fastcall*)(void*, void*))vtbl[8])(info, nullptr);
        }
        if (*txdLoaded) {
            L("[%d] recycle: RemoveTxd slot=%d", id, slot);
            TxdRemoveTxd(slot);
            *txdLoaded = 0;
        }

        L("[%d] LoadTxd slot=%d %s", id, slot, txd);
        if (!LoadTxd(slot, txd)) return CS_ERR_TXD_LOAD;
        *txdLoaded = 1;
        TxdAddRef(slot);

        if (!*modelCreated) {
            L("[%d] AddPedModel", id);
            info = (uint8_t*)AddPedModel(id);
            if (!info) return CS_ERR_ADDMODEL;

            // copy ped-specific fields (ped type, stat, anim group, colmodel...)
            L("[%d] info=%p, base model=%d", id, info, basePlayerModel);
            uint8_t* base = (uint8_t*)MODEL_INFO_PTRS[basePlayerModel];
            if (!base) { L("[%d] base model info is null", id); return CS_ERR_ADDMODEL; }
            // CBaseModelInfo::m_pColModel (+0x14) must not be null: the renderer
            // reads the bounding box from it every frame (crash at 0x5334FE).
            // Shared pointer from the base ped; we never delete our model so no double free.
            memcpy(info + 0x14, base + 0x14, 4);
            // CPedModelInfo: hit col model (+0x24), anim group, ped type, stat type, ...
            memcpy(info + 0x24, base + 0x24, 0x20);
            *modelCreated = 1;
        }

        L("[%d] set txd index", id);
        *(int16_t*)(info + 0x0A) = (int16_t)slot; // txd index

        TxdSetCurrent(slot);
        L("[%d] RwStreamOpen %s", id, dff);
        void* stream = RwStreamOpen(rwSTREAMFILENAME, rwSTREAMREAD, dff);
        if (!stream) return CS_ERR_DFF_OPEN;

        void* clump = nullptr;
        if (RwStreamFind(stream, rwID_CLUMP, nullptr, nullptr))
            clump = RpClumpRead(stream);
        RwStreamClose(stream, nullptr);
        if (!clump) return CS_ERR_DFF_CLUMP;

        L("[%d] PedSetClump clump=%p", id, clump);
        PedSetClump(info, nullptr, clump);

        // mark as already loaded so the streamer never tries to read it from an IMG
        uint8_t* si = (uint8_t*)(STREAM_INFO + (uintptr_t)id * 0x14);
        si[0x10] = 1;
        // objects (toys) get created/destroyed at runtime: also tell the streamer
        // not to unload the model (streaming flags byte at +0x06) - it has no IMG entry
        if (keepInMemory) si[0x06] |= 0x0E;
        L("[%d] done OK", id);
        return CS_OK;
    }
    __except (EXCEPTION_EXECUTE_HANDLER) {
        L("[%d] EXCEPTION caught", id);
        return CS_ERR_EXCEPTION;
    }
}

// protectMask: bit i set = slot i (id base+i) is in use and must NOT be recycled.
static int AddToPool(Pool& P, const char* dff, const char* txd, const char* name,
                     int basePlayerModel, unsigned protectMask)
{
    if (!dff || !txd || !name || !*name) return CS_ERR_ARGS;
    InitPools();

    char key[64];
    size_t n = strlen(name);
    if (n > sizeof(key) - 1) n = sizeof(key) - 1;
    for (size_t i = 0; i < n; ++i) key[i] = (char)tolower((unsigned char)name[i]);
    key[n] = 0;

    // already in the pool?
    for (int i = 0; i < P.count; ++i) {
        if (P.slots[i].used && strcmp(P.slots[i].key, key) == 0) {
            P.slots[i].stamp = ++g_tick;
            return P.base + i;
        }
    }

    // pick a slot: free one first, otherwise the least recently used unprotected one
    int pick = -1;
    for (int i = 0; i < P.count; ++i)
        if (!P.slots[i].used) { pick = i; break; }
    if (pick < 0) {
        for (int i = 0; i < P.count; ++i) {
            if (protectMask & (1u << i)) continue;
            if (pick < 0 || P.slots[i].stamp < P.slots[pick].stamp) pick = i;
        }
    }
    if (pick < 0) return CS_ERR_NO_SLOTS;

    Slot& sl = P.slots[pick];
    int id = P.base + pick;
    if (sl.used) L("[%d] evicting '%s' for '%s'", id, sl.key, key);
    sl.used = false;                       // stays unused if loading fails

    char slotName[24];
    snprintf(slotName, sizeof(slotName), "%s%d", P.txdPrefix, pick); // fixed per id: no txd slot leak

    int mc = sl.modelCreated ? 1 : 0, tl = sl.txdLoaded, ts = sl.txdSlot;
    int rc = LoadIntoModel(id, dff, txd, slotName, basePlayerModel, &mc, &tl, &ts, P.keepInMemory);
    sl.modelCreated = mc != 0; sl.txdLoaded = tl; sl.txdSlot = ts;
    if (rc != CS_OK) return rc;

    sl.used = true;
    strcpy(sl.key, key);
    sl.stamp = ++g_tick;
    return id;
}

// ---- exports (cdecl, undecorated) -----------------------------------------
extern "C" {

// SKINS. Returns model id (312..319) or a negative CS_ERR_* code.
// Same name again -> cached id, no reload (while it stays in the pool).
// protectModelId: skin id that must NOT be recycled (the one being worn); -1 = none.
__declspec(dllexport) int CS_AddSkin(const char* dff, const char* txd,
                                     const char* name, int basePlayerModel,
                                     int protectModelId)
{
    InitPools();
    unsigned mask = 0;
    int idx = protectModelId - SKIN_BASE;
    if (idx >= 0 && idx < SKIN_COUNT) mask = 1u << idx;
    return AddToPool(g_pools[0], dff, txd, name, basePlayerModel, mask);
}

// TOYS. Returns an object model id (380..385) or a negative CS_ERR_* code.
// protectMask: bit i = toy id (380+i) is currently worn / has a live object.
__declspec(dllexport) int CS_AddToy(const char* dff, const char* txd,
                                    const char* name, int basePlayerModel,
                                    int protectMask)
{
    InitPools();
    return AddToPool(g_pools[1], dff, txd, name, basePlayerModel, (unsigned)protectMask);
}

// Free (unused) skin slots. Skins beyond this are still fine: LRU recycling.
__declspec(dllexport) int CS_SlotsLeft()
{
    InitPools();
    int c = 0;
    for (int i = 0; i < SKIN_COUNT; ++i) if (!g_pools[0].slots[i].used) ++c;
    return c;
}

} // extern "C"

BOOL APIENTRY DllMain(HMODULE, DWORD, LPVOID) { return TRUE; }
