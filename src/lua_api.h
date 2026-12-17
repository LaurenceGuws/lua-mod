#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>

#if LUA_VERSION_NUM != 505 || LUA_VERSION_RELEASE_NUM < 50501
#error "Lua module requires Lua 5.5.1 or a compatible 5.5 patch release"
#endif
