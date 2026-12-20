// The part of UE4SS v4.0.0 (30afe5ff) this mod uses, declared by hand so the
// build needs no UE4SS source tree. Names and signatures are checked by the
// linker against ue4ss.def, and that file against the real UE4SS.dll by
// build.py. The order of the virtual functions is NOT checked by the linker:
// it must stay the one of UE4SS/include/Mod/CppUserModBase.hpp.
#pragma once

#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

#ifndef RC_API
#define RC_API __declspec(dllimport)
#endif

namespace RC
{
#ifndef RC_ABI_LUA_DECLARED // the test brings the real class
    namespace LuaMadeSimple
    {
        // Only ever used by reference: its layout is not needed.
        class Lua
        {
          public:
            using LuaFunction = int (*)(const Lua&);

            RC_API auto register_function(const std::string& name, const LuaFunction&) const -> void;
            [[nodiscard]] RC_API auto is_string(int32_t force_index = 1) const -> bool;
            // Reads up to the first zero byte and takes the value off the stack.
            [[nodiscard]] RC_API auto get_string(int32_t force_index = 1) const -> std::string_view;
            [[nodiscard]] RC_API auto is_number(int32_t force_index = 1) const -> bool;
            [[nodiscard]] RC_API auto get_number(int32_t force_index = 1) const -> double;
            [[nodiscard]] RC_API auto is_integer(int32_t force_index = 1) const -> bool;
            [[nodiscard]] RC_API auto get_integer(int32_t force_index = 1) const -> int64_t;
            [[nodiscard]] RC_API auto get_bool(int32_t force_index = 1) const -> bool;
            RC_API auto set_integer(int64_t value) const -> void;
            RC_API auto set_string(const char* str, size_t len) const -> void;
            RC_API auto set_number(double number) const -> void;
            RC_API auto set_bool(bool value) const -> void;
            RC_API auto set_nil() const -> void;
            RC_API auto get_stack_size() const -> int32_t;
            RC_API auto discard_value(int32_t force_index = 1) const -> void;
        };
    } // namespace LuaMadeSimple
#endif

    namespace GUI
    {
        class GUITab;
    }

    using Lua = LuaMadeSimple::Lua;
    using StringViewType = std::wstring_view;

    class CppUserModBase
    {
      protected:
        std::vector<std::shared_ptr<GUI::GUITab>> GUITabs{};

      public:
        std::wstring ModName{};
        std::wstring ModVersion{};
        std::wstring ModDescription{};
        std::wstring ModAuthors{};
        std::wstring ModIntendedSDKVersion{};

        RC_API CppUserModBase();
        RC_API virtual ~CppUserModBase();

        RC_API virtual auto on_update() -> void;
        RC_API virtual auto on_unreal_init() -> void;
        RC_API virtual auto on_ui_init() -> void;
        RC_API virtual auto on_program_start() -> void;
        RC_API virtual auto on_lua_start(StringViewType, Lua&, Lua&, Lua&, std::vector<Lua*>&) -> void;
        RC_API virtual auto on_lua_start(Lua&, Lua&, Lua&, std::vector<Lua*>&) -> void;
        RC_API virtual auto on_lua_stop(StringViewType, Lua&, Lua&, Lua&, std::vector<Lua*>&) -> void;
        RC_API virtual auto on_lua_stop(Lua&, Lua&, Lua&, std::vector<Lua*>&) -> void;
        RC_API virtual auto on_dll_load(StringViewType) -> void;
        RC_API virtual auto render_tab() -> void;
        RC_API virtual auto on_lua_start(StringViewType, Lua&, Lua&, Lua&, Lua*) -> void;
        RC_API virtual auto on_lua_start(Lua&, Lua&, Lua&, Lua*) -> void;
        RC_API virtual auto on_lua_stop(StringViewType, Lua&, Lua&, Lua&, Lua*) -> void;
        RC_API virtual auto on_lua_stop(Lua&, Lua&, Lua&, Lua*) -> void;
        RC_API virtual auto on_cpp_mods_loaded() -> void;
    };
} // namespace RC

// The Unreal objects of UE4SS (deps/first/Unreal), only as far as objects.hpp
// uses them: no data members, so nothing here depends on their layout, except
// FWeakObjectPtr, which objects.hpp keeps in room larger than it needs. All are
// non-virtual exported members; the linker checks every name.
namespace RC::Unreal
{
    class UClass;
    class UFunction;
    class UObject;
    class FProperty;
    // Only ever used by reference (GetNamePrivate): its layout is not needed.
    class FName
    {
      public:
        RC_API auto ToString() -> std::wstring;
    };
    enum EObjectFlags : int32_t
    {
    };
    enum EInternalObjectFlags : int32_t
    {
    };
    struct FWeakObjectPtr;
    namespace coopsync_access
    {
        struct Fields; // objects.hpp: walks a function's parameters
    }

    class UObjectBase
    {
      public:
        RC_API auto GetClassPrivate() -> UClass*&;
        RC_API auto GetNamePrivate() -> FName&;
        RC_API auto GetObjectFlags() -> EObjectFlags&;
        RC_API auto GetOuterPrivate() -> UObject*&;
    };

    class UObjectBaseUtility : public UObjectBase
    {
    };

    class UObject : public UObjectBaseUtility
    {
      public:
        RC_API auto GetFunctionByNameInChain(const wchar_t* name) -> UFunction*;
        RC_API auto ProcessEvent(UFunction* function, void* params) -> void;
        RC_API auto GetPropertyByNameInChain(const wchar_t* name) -> FProperty*;
        RC_API auto HasAnyInternalFlags(EInternalObjectFlags flags) -> bool;
    };

    class FFieldClass
    {
      public:
        RC_API auto GetCastFlags() const -> uint64_t;
    };

    class FField
    {
      public:
        RC_API auto GetName() -> std::wstring;

      private:
        RC_API auto GetNext() -> FField*&;
        RC_API auto GetClassPrivate() -> FFieldClass*&;
        friend struct coopsync_access::Fields;
    };

    // The engine's string: an array of characters with the closing zero, in
    // memory of the game's allocator.
    class FString
    {
      public:
        wchar_t* data;
        int32_t num;
        int32_t max;
    };
    class FOutputDevice;

    class FProperty : public FField
    {
      public:
        RC_API auto GetOffset_Internal() -> int32_t&;
        RC_API auto GetElementSize() -> int32_t&;
        // A value's comparison and copy, the game's own (settings.hpp).
        RC_API auto GetArrayDim() -> int32_t&;
        RC_API auto HasAnyPropertyFlags(uint64_t flags) const -> bool;
        RC_API auto Identical(const void* a, const void* b, uint32_t port_flags) -> bool;
        RC_API auto InitializeValue(void* dest) const -> void;
        RC_API auto CopyCompleteValue(void* dest, const void* src) const -> void;
        RC_API auto DestroyValue(void* dest) const -> void;
        // A value as text and back (proptext.hpp).
        RC_API auto ExportTextItem_Direct(FString& out, const void* value, const void* default_value, UObject* parent, int32_t port_flags,
                                          UObject* root) const -> void;
        RC_API auto ImportText_Direct(const wchar_t* text, void* value, UObject* owner, int32_t port_flags, FOutputDevice* errors) const
                -> const wchar_t*;
    };

    class UField : public UObject
    {
    };

    class UStruct : public UField
    {
      public:
        RC_API auto GetChildProperties() -> FField*&;
        RC_API auto GetSuperStruct() -> UStruct*&;
        // The struct's own construction and destruction of a value (persist.hpp).
        RC_API auto InitializeStruct(void* dest, int32_t array_dim) const -> void;
        RC_API auto DestroyStruct(void* dest, int32_t array_dim) const -> void;
        RC_API auto GetStructureSize() const -> int32_t;
    };

    class UScriptStruct : public UStruct
    {
    };
    template <typename T>
    class TObjectPtr
    {
      public:
        T* ptr;
    };
    class FStructProperty : public FProperty
    {
      public:
        RC_API auto GetStruct() -> TObjectPtr<UScriptStruct>&;
    };

    // The game's allocator: what the game frees, or has filled, goes through it.
    struct FMemory
    {
        RC_API static auto Malloc(size_t count, uint32_t alignment) -> void*;
        RC_API static auto Free(void* original) -> void;
    };

    struct FFrame;

    // What a hook on one native function is given (UnrealScriptFunctionCallableContext).
    class UnrealScriptFunctionCallableContext
    {
      public:
        UObject* Context;
        FFrame& TheStack;
        void* RESULT_DECL;
    };
    using UnrealScriptFunctionCallable = std::function<void(UnrealScriptFunctionCallableContext&, void*)>;

    class UFunction : public UStruct
    {
      public:
        RC_API auto GetParmsSize() -> uint16_t&;
        RC_API auto RegisterPreHook(const UnrealScriptFunctionCallable& callback, void* data) -> int32_t;
        RC_API auto RegisterPostHook(const UnrealScriptFunctionCallable& callback, void* data) -> int32_t;
        RC_API auto UnregisterHook(int32_t id) -> bool;
    };

    struct FWeakObjectPtr
    {
        int32_t ObjectIndex;
        int32_t ObjectSerialNumber;
        RC_API FWeakObjectPtr(const UObject* object);
        RC_API auto Get() const -> UObject*;
    };

    namespace UObjectGlobals
    {
        RC_API auto FindFirstOf(const wchar_t* class_name) -> UObject*;
        RC_API auto FindObjects(size_t count, const wchar_t* class_name, const wchar_t* object_short_name, std::vector<UObject*>& out,
                                int32_t required_flags, int32_t banned_flags, bool exact_class) -> void;
    }

    // The engine's listener (UObjectArray.h; UE4SS' UObjectArray.hpp the
    // same): called through its virtual functions by the game itself, so their
    // order is the engine's: destructor, NotifyUObjectCreated,
    // OnUObjectArrayShutdown. Not imported: only the derived class is made.
    class FUObjectCreateListener
    {
      public:
        virtual ~FUObjectCreateListener() = default;
        virtual void NotifyUObjectCreated(const UObjectBase* object, int32_t index) = 0;
        virtual void OnUObjectArrayShutdown() = 0;
    };

    class FUObjectDeleteListener
    {
      public:
        virtual ~FUObjectDeleteListener() = default;
        virtual void NotifyUObjectDeleted(const UObjectBase* object, int32_t index) = 0;
        virtual void OnUObjectArrayShutdown() = 0;
    };

    struct FUObjectItem
    {
        RC_API auto GetUObject() const -> UObject*;
        RC_API auto IsUnreachable() const -> bool;
        RC_API auto IsPendingKill() const -> bool;
    };

    class FUObjectArray
    {
      public:
        RC_API static auto AddUObjectCreateListener(FUObjectCreateListener* listener) -> void;
        RC_API static auto RemoveUObjectCreateListener(FUObjectCreateListener* listener) -> void;
        RC_API static auto AddUObjectDeleteListener(FUObjectDeleteListener* listener) -> void;
        RC_API static auto RemoveUObjectDeleteListener(FUObjectDeleteListener* listener) -> void;
        RC_API static auto IndexToObject(int32_t index) -> FUObjectItem*;
    };

    // The engine's object tables as UE4SS reads them (objects.hpp asks whether
    // they passed UE4SS' self test before it uses them).
    class FUObjectHashTables
    {
      public:
        // (class or null, path, exact class, through the hash tables)
        RC_API static auto StaticFindObjectByPath(UClass* cls, const wchar_t* path, bool exact_class, bool hashed) -> UObject*;
    };

    class AActor;
    enum EEndPlayReason : int32_t
    {
    };

    // A script function's frame: its function, the next byte of its script
    // and its variables.
    struct FFrame
    {
        RC_API auto Node() -> UFunction*&;
        RC_API auto Code() -> uint8_t*&;
        RC_API auto Locals() -> uint8_t*&;
        RC_API auto Object() -> UObject*&;
    };

    // UE4SS' hooks on the game's own functions (Unreal/Hooks.hpp). The
    // overloads that return an id can be taken out again (UnregisterCallback),
    // which a DLL that may be unloaded needs.
    namespace Hook
    {
        template <typename T>
        class TCallbackIterationData;

        // Passed by value: made by its own exported constructor in room larger
        // than it needs, destroyed by the function called (MSVC x64).
        struct FCallbackOptions
        {
            RC_API FCallbackOptions();
            RC_API FCallbackOptions(const FCallbackOptions&);
            RC_API ~FCallbackOptions();
            alignas(16) unsigned char room[512];
        };

        using ProcessEventCallback = std::function<void(TCallbackIterationData<void>&, UObject*, UFunction*, void*)>;
        using ScriptCallback = std::function<void(TCallbackIterationData<void>&, UObject*, FFrame&, void*)>;
        using EndPlayCallback = std::function<void(TCallbackIterationData<void>&, AActor*, EEndPlayReason)>;

        RC_API auto RegisterProcessEventPreCallback(ProcessEventCallback, FCallbackOptions) -> uint64_t;
        RC_API auto RegisterProcessEventPostCallback(ProcessEventCallback, FCallbackOptions) -> uint64_t;
        RC_API auto RegisterProcessLocalScriptFunctionPreCallback(ScriptCallback, FCallbackOptions) -> uint64_t;
        RC_API auto RegisterProcessLocalScriptFunctionPostCallback(ScriptCallback, FCallbackOptions) -> uint64_t;
        RC_API auto RegisterEndPlayPreCallback(EndPlayCallback, FCallbackOptions) -> uint64_t;
        RC_API auto UnregisterCallback(uint64_t id) -> bool;
    } // namespace Hook
} // namespace RC::Unreal

namespace RC
{
    class UE4SSRuntime
    {
      public:
        RC_API static auto IsProcessEventAvailable() -> bool;
        RC_API static auto IsFUObjectHashTablesAvailable() -> bool;
    };
} // namespace RC

namespace RC::LuaType
{
    // Pushes the object to Lua as UE4SS' own UObject, as FindFirstOf does.
    RC_API auto auto_construct_object(const LuaMadeSimple::Lua& lua, Unreal::UObject* object) -> void;
}
