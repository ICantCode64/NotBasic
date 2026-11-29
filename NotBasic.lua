local util = require("./util")
local ffi = require("ffi")

local isWin = ffi.os == "Windows"

if isWin then
    ffi.cdef[[ void Sleep(unsigned long ms); ]]
    ffi.cdef[[
        int CreateDirectoryA(const char* lpPathName, void* lpSecurityAttributes);
        int RemoveDirectoryA(const char* lpPathName);
    ]]
else
    ffi.cdef[[ int usleep(unsigned int usec); ]]
    ffi.cdef[[
        int mkdir(const char* pathname, unsigned int mode);
        int rmdir(const char* pathname);
    ]]
end


local BlockStack = {}
local Functions = {}
local Variables = {}
local IncludedFiles = {}
local CallbackRefs = {}
local CurrentDir = "."

local PreprocStack = {}
local Defines = {}
if ffi.os == "Windows" then
    Defines["WINDOWS"] = ""
else
    Defines["POSIX"] = ""
    if ffi.os == "OSX" then
        Defines["OSX"] = ""
        Defines["MACOS"] = ""
    end
end

local NilTokens = {
    ["nil"] = true,
    ["null"] = true,
    ["Null"] = true,
}

local typed
local typed_mt

local function numtype(n)
    return (n % 1 == 0) and "int" or "float"
end

local function unwrap(v)
    if type(v) == "table" and v.Type ~= nil then return v.Value end
    return v
end

typed_mt = {
    __eq = function(a, b) return unwrap(a) == unwrap(b) end,
    __lt = function(a, b) return unwrap(a) < unwrap(b) end,
    __le = function(a, b) return unwrap(a) <= unwrap(b) end,
    __add = function(a, b) local r = unwrap(a) + unwrap(b); return typed(numtype(r), r) end,
    __sub = function(a, b) local r = unwrap(a) - unwrap(b); return typed(numtype(r), r) end,
    __mul = function(a, b) local r = unwrap(a) * unwrap(b); return typed(numtype(r), r) end,
    __div = function(a, b) local r = unwrap(a) / unwrap(b); return typed("float", r) end,
    __concat = function(a, b)
        return typed("string", tostring(unwrap(a)) .. tostring(unwrap(b)))
    end,
    __tostring = function(a) return tostring(unwrap(a)) end,
}

typed = function(t, v)
    return setmetatable({ Type = t, Value = v, __isTypedTable = true }, typed_mt)
end

local function is_preproc_active()
    for _, frame in ipairs(PreprocStack) do
        if not frame.active then
            return false
        end
    end
    return true
end

local function expand_defines(line)
    if not next(Defines) then return line end

    local out = {}
    local i = 1
    local len = #line
    local inQuote = nil

    while i <= len do
        local c = line:sub(i, i)
        if inQuote then
            table.insert(out, c)
            if c == inQuote then
                inQuote = nil
            end
            i = i + 1
        elseif c == "'" or c == '"' then
            inQuote = c
            table.insert(out, c)
            i = i + 1
        elseif c:match("[%a_]") then
            local word = line:match("^([%a_][%w_]*)", i)
            local val = Defines[word]
            if val ~= nil and val ~= "" then
                table.insert(out, tostring(val))
            else
                table.insert(out, word)
            end
            i = i + #word
        else
            table.insert(out, c)
            i = i + 1
        end
    end

    return table.concat(out)
end

local function format_value(v)
    if v.Type == "array" then
        local items = {}
        for _, item in ipairs(v.Value) do
            table.insert(items, format_value(item))
        end
        return "[" .. table.concat(items, ", ") .. "]"
    end
    if v.Type == "cdata" then
        return tostring(v.Value)
    end
    return tostring(v.Value)
end

local function wrap_raw(val)
    if type(val) == "table" and val.Type ~= nil and val.Value ~= nil then
        return val
    end
    local t = type(val)
    if t == "nil"      then return { Type = "nil", Value = nil } end
    if t == "boolean"  then return { Type = "bool", Value = val } end
    if t == "string"   then return { Type = "string", Value = val } end
    if t == "number"   then return { Type = (val % 1 == 0) and "int" or "float", Value = val } end
    if t == "cdata" or t == "userdata" then return { Type = "cdata", Value = val } end
    if t == "table"    then return { Type = "array", Value = val } end
    return { Type = "nil", Value = nil }
end

local function make_num(n)
    local t = (n % 1 == 0) and "int" or "float"
    return { Type = t, Value = n }
end

local Language = {
    ["Print"] = {
        Arguments = -1,
        Callback = function(args)
            local str = ""
            for _, v in ipairs(args) do
                str = str .. format_value(v) .. "    "
            end
            print(str)
        end
    },
    ["Input"] = {
        Arguments = -1,
        Callback = function(args)
            if args[1] then io.write(tostring(args[1].Value)) end
            local line = io.read("*l") or ""
            return { Type = "string", Value = line }
        end
    },
    ["Execute"] = {
        Arguments = 1,
        Callback = function(args)
            local cmd = tostring(args[1].Value)
            local res = os.execute(cmd)
            return { Type = "int", Value = res }
        end
    },
    ["Clear"] = {
        Arguments = 0,
        Callback = function()
            io.write("\27[2J\27[H")
            io.flush()
        end
    },
    ["Home"] = {
        Arguments = 0,
        Callback = function()
            io.write("\27[H")
            io.flush()
        end
    },
    ["Exit"] = {
        Arguments = 1,
        Callback = function(args)
            os.exit(args[1].Value)
        end
    },
    ["Seed"] = {
        Arguments = 1,
        Callback = function(args)
            math.randomseed(args[1].Value)
        end
    },
    ["Time"] = {
        Arguments = 0,
        Callback = function(args)
            return { Type = "float", Value = os.time() }
        end
    },
    ["Date"] = {
        Arguments = 1,
        Callback = function(args)
            local fmt = tostring(args[1].Value) or "%c"
            local date_str = os.date(fmt)
            return { Type = "string", Value = date_str }
        end
    },
    ["Sleep"] = {
        Arguments = 1,
        Callback = function(args)
            local ms = tonumber(args[1].Value) or 0
            if isWin then
                ffi.C.Sleep(ms)
            else
                ffi.C.usleep(ms * 1000)
            end
        end
    },
    ["Test"] = {
        Arguments = 2,
        Callback = function(args)
            local typetoexpect = tostring(args[1].Value)
            local tocheck = tostring(args[2].Type)

            return { Type = "bool", Value = typetoexpect == tocheck }
        end
    },

    ["Error"] = {
        Arguments = -1,
        Callback = function(args)
            local str = ""
            for _, v in ipairs(args) do
                str = str .. format_value(v) .. "    "
            end
            error(str)
        end
    },

    ["GetDefine"] = {
        Arguments = 1,
        Callback = function(args)
            local name = tostring(args[1].Value)
            local val = Defines[name]
            if val == nil then
                return { Type = "nil", Value = nil }
            end
            return ParseValue(tostring(val))
        end
    },
    ["SetDefine"] = {
        Arguments = -1,
        Callback = function(args)
            if #args < 1 or #args > 2 then
                error("SetDefine expects (name) or (name, value)")
            end
            local name = tostring(args[1].Value)
            if #args == 1 then
                Defines[name] = ""
            elseif args[2].Type == "string" then
                Defines[name] = "'" .. args[2].Value .. "'"
            else
                Defines[name] = tostring(args[2].Value)
            end
        end
    },

    ["Push"] = {
        Arguments = 2,
        Callback = function(args)
            if args[1].Type ~= "array" then error("Push expects an array as first argument") end
            table.insert(args[1].Value, args[2])
        end
    },
    ["Pop"] = {
        Arguments = 1,
        Callback = function(args)
            if args[1].Type ~= "array" then error("Pop expects an array") end
            return table.remove(args[1].Value) or { Type = "nil", Value = nil }
        end
    },
    ["Len"] = {
        Arguments = 1,
        Callback = function(args)
            if args[1].Type ~= "array" and args[1].Type ~= "string" then
                error("Len expects an array or string")
            end
            return { Type = "int", Value = #args[1].Value }
        end
    },

    ["Concat"] = {
        Arguments = -1,
        Callback = function(args)
            if #args < 2 then error("Concat expects (separator, item1, ...)") end
            local sep = tostring(args[1].Value)
            local out = {}
            for i = 2, #args do
                table.insert(out, format_value(args[i]))
            end
            return { Type = "string", Value = table.concat(out, sep) }
        end
    },
    ["Contact"] = {
        Arguments = -1,
        Callback = function(args)
            return RunCommand("Concat", args)
        end
    },
    ["Split"] = {
        Arguments = 2,
        Callback = function(args)
            local parts = util.split(args[1].Value, args[2].Value)
            local t = {}
            for _, part in ipairs(parts) do
                table.insert(t, { Type = "string", Value = part })
            end
            return { Type = "array", Value = t }
        end
    },
    ["Upper"] = {
        Arguments = 1,
        Callback = function(args)
            return { Type = "string", Value = string.upper(tostring(args[1].Value)) }
        end
    },
    ["Lower"] = {
        Arguments = 1,
        Callback = function(args)
            return { Type = "string", Value = string.lower(tostring(args[1].Value)) }
        end
    },
    ["Trim"] = {
        Arguments = 1,
        Callback = function(args)
            return { Type = "string", Value = tostring(args[1].Value):match("^%s*(.-)%s*$") }
        end
    },
    ["Replace"] = {
        Arguments = 3,
        Callback = function(args)
            local s = tostring(args[1].Value)
            local find = tostring(args[2].Value):gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
            local repl = tostring(args[3].Value):gsub("%%", "%%%%")
            return { Type = "string", Value = (s:gsub(find, repl)) }
        end
    },
    ["Sub"] = {
        Arguments = 3,
        Callback = function(args)
            return { Type = "string", Value = string.sub(tostring(args[1].Value), args[2].Value, args[3].Value) }
        end
    },
    ["Contains"] = {
        Arguments = 2,
        Callback = function(args)
            local found = string.find(tostring(args[1].Value), tostring(args[2].Value), 1, true) ~= nil
            return { Type = "bool", Value = found }
        end
    },
    ["StartsWith"] = {
        Arguments = 2,
        Callback = function(args)
            local s, prefix = tostring(args[1].Value), tostring(args[2].Value)
            return { Type = "bool", Value = s:sub(1, #prefix) == prefix }
        end
    },
    ["EndsWith"] = {
        Arguments = 2,
        Callback = function(args)
            local s, suffix = tostring(args[1].Value), tostring(args[2].Value)
            return { Type = "bool", Value = suffix == "" or s:sub(-#suffix) == suffix }
        end
    },
    ["ToString"] = {
        Arguments = 1,
        Callback = function(args)
            return { Type = "string", Value = format_value(args[1]) }
        end
    },
    ["ToNumber"] = {
        Arguments = 1,
        Callback = function(args)
            local n = tonumber(args[1].Value)
            if not n then error("Cannot convert to number: " .. tostring(args[1].Value)) end
            return make_num(n)
        end
    },

    ["Abs"] = {
        Arguments = 1,
        Callback = function(args) return make_num(math.abs(args[1].Value)) end
    },
    ["Floor"] = {
        Arguments = 1,
        Callback = function(args) return { Type = "int", Value = math.floor(args[1].Value) } end
    },
    ["Ceil"] = {
        Arguments = 1,
        Callback = function(args) return { Type = "int", Value = math.ceil(args[1].Value) } end
    },
    ["Round"] = {
        Arguments = 1,
        Callback = function(args) return { Type = "int", Value = math.floor(args[1].Value + 0.5) } end
    },
    ["Sqrt"] = {
        Arguments = 1,
        Callback = function(args) return make_num(math.sqrt(args[1].Value)) end
    },
    ["Pow"] = {
        Arguments = 2,
        Callback = function(args) return make_num(args[1].Value ^ args[2].Value) end
    },
    ["Sin"] = {
        Arguments = 1,
        Callback = function(args) return make_num(math.sin(args[1].Value)) end
    },
    ["Cos"] = {
        Arguments = 1,
        Callback = function(args) return make_num(math.cos(args[1].Value)) end
    },
    ["Tan"] = {
        Arguments = 1,
        Callback = function(args) return make_num(math.tan(args[1].Value)) end
    },
    ["Min"] = {
        Arguments = -1,
        Callback = function(args)
            if #args == 0 then error("Min requires at least 1 argument") end
            local best = args[1].Value
            for i = 2, #args do
                if args[i].Value < best then best = args[i].Value end
            end
            return make_num(best)
        end
    },
    ["Max"] = {
        Arguments = -1,
        Callback = function(args)
            if #args == 0 then error("Max requires at least 1 argument") end
            local best = args[1].Value
            for i = 2, #args do
                if args[i].Value > best then best = args[i].Value end
            end
            return make_num(best)
        end
    },
    ["Random"] = {
        Arguments = -1,
        Callback = function(args)
            if #args == 0 then return { Type = "float", Value = math.random() } end
            if #args == 1 then return { Type = "int", Value = math.random(args[1].Value) } end
            if #args == 2 then return { Type = "int", Value = math.random(args[1].Value, args[2].Value) } end
            error("Random expects 0, 1, or 2 arguments")
        end
    },
    ["RandomSeed"] = {
        Arguments = 1,
        Callback = function(args) math.randomseed(args[1].Value) end
    },

    ["ReadFile"] = {
        Arguments = 1,
        Callback = function(args)
            local f, err = io.open(args[1].Value, "rb")
            if not f then error("ReadFile failed: " .. tostring(err)) end
            local content = f:read("*a")
            f:close()
            return { Type = "string", Value = content }
        end
    },
    ["WriteFile"] = {
        Arguments = 2,
        Callback = function(args)
            local f, err = io.open(args[1].Value, "wb")
            if not f then error("WriteFile failed: " .. tostring(err)) end
            f:write(tostring(args[2].Value))
            f:close()
            return { Type = "bool", Value = true }
        end
    },
    ["AppendFile"] = {
        Arguments = 2,
        Callback = function(args)
            local f, err = io.open(args[1].Value, "ab")
            if not f then error("AppendFile failed: " .. tostring(err)) end
            f:write(tostring(args[2].Value))
            f:close()
            return { Type = "bool", Value = true }
        end
    },
    ["FileExists"] = {
        Arguments = 1,
        Callback = function(args)
            local f = io.open(args[1].Value, "rb")
            if f then
                f:close()
                return { Type = "bool", Value = true }
            end
            return { Type = "bool", Value = false }
        end
    },
    ["DeleteFile"] = {
        Arguments = 1,
        Callback = function(args)
            local ok, err = os.remove(args[1].Value)
            if not ok then error("DeleteFile failed: " .. tostring(err)) end
            return { Type = "bool", Value = true }
        end
    },
    ["RenameFile"] = {
        Arguments = 2,
        Callback = function(args)
            local ok, err = os.rename(args[1].Value, args[2].Value)
            if not ok then error("RenameFile failed: " .. tostring(err)) end
            return { Type = "bool", Value = true }
        end
    },
    ["ListDir"] = {
        Arguments = 1,
        Callback = function(args)
            local dir = tostring(args[1].Value)
            local isWin = package.config:sub(1, 1) == "\\"
            local cmd = isWin and ('dir /b "' .. dir .. '"') or ('ls -1A "' .. dir .. '"')
            local p = io.popen(cmd)
            if not p then error("ListDir failed for: " .. dir) end
            local entries = {}
            for line in p:lines() do
                if line ~= "" then
                    table.insert(entries, { Type = "string", Value = line })
                end
            end
            p:close()
            return { Type = "array", Value = entries }
        end
    },
    ["CreateDir"] = {
        Arguments = 1,
        Callback = function(args)
            local path = tostring(args[1].Value)
            if isWin then
                local ok = ffi.C.CreateDirectoryA(path, nil) ~= 0
                if not ok then error("CreateDir failed for: " .. path) end
            else
                local ok = ffi.C.mkdir(path, tonumber("755", 8)) == 0
                if not ok then error("CreateDir failed for: " .. path) end
            end
            return { Type = "bool", Value = true }
        end
    },
    ["RemoveDir"] = {
        Arguments = 1,
        Callback = function(args)
            local path = tostring(args[1].Value)
            if isWin then
                local ok = ffi.C.RemoveDirectoryA(path) ~= 0
                if not ok then error("RemoveDir failed for: " .. path) end
            else
                local ok = ffi.C.rmdir(path) == 0
                if not ok then error("RemoveDir failed for: " .. path) end
            end
            return { Type = "bool", Value = true }
        end
    },
    ["IsDir"] = {
        Arguments = 1,
        Callback = function(args)
            local path = tostring(args[1].Value)
            local isWin = package.config:sub(1, 1) == "\\"
            local cmd = isWin and ('if exist "' .. path .. '\\" (echo true) else (echo false)') or ('[ -d "' .. path .. '" ] && echo true || echo false')
            local p = io.popen(cmd)
            if not p then error("IsDir failed for: " .. path) end
            local result = p:read("*l")
            p:close()
            return { Type = "bool", Value = result == "true" }
        end
    },

    ["FFIDef"] = {
        Arguments = 1,
        Callback = function(args)
            ffi.cdef(tostring(args[1].Value))
            return { Type = "bool", Value = true }
        end
    },
    ["FFILoad"] = {
        Arguments = 1,
        Callback = function(args)
            local name = tostring(args[1].Value)
            local lib = (name == "C") and ffi.C or ffi.load(name)
            return { Type = "cdata", Value = lib }
        end
    },
    ["FFICall"] = {
        Arguments = -1,
        Callback = function(args)
            if #args < 2 then error("FFICall expects (lib, funcName, ...args)") end
            local lib = args[1].Value
            local fnName = tostring(args[2].Value)

            local rawArgs = {}
            for i = 3, #args do
                local a = args[i]
                if a.Type == "nil" then
                    rawArgs[i - 2] = nil
                else
                    rawArgs[i - 2] = a.Value
                end
            end

            local res = lib[fnName](unpack(rawArgs, 1, #args - 2))
            if type(res) == "cdata" then
                if tostring(res) == "false" or tostring(res) == "true" then
                    res = (tostring(res) == "true")
                else
                    local ok, num = pcall(tonumber, res)
                    if ok and num then res = num end
                end
            elseif type(res) == "number" then
                res = tonumber(res)
            end
            return wrap_raw(res)
        end
    },
    ["FFINew"] = {
        Arguments = -1,
        Callback = function(args)
            if #args < 1 then error("FFINew expects (ctype, ...initArgs)") end
            local ctype = tostring(args[1].Value)
            local init = {}
            for i = 2, #args do
                init[i - 1] = args[i].Value
            end
            local ptr = ffi.new(ctype, unpack(init, 1, #args - 1))
            return { Type = "cdata", Value = ptr }
        end
    },
    ["FFIStr"] = {
        Arguments = -1,
        Callback = function(args)
            if #args < 1 or #args > 2 then error("FFIStr expects (cdata, [len])") end
            local s = args[2] and ffi.string(args[1].Value, args[2].Value) or ffi.string(args[1].Value)
            return { Type = "string", Value = s }
        end
    },
    ["FFIGet"] = {
        Arguments = 2,
        Callback = function(args)
            local val = args[1].Value[args[2].Value]
            if type(val) == "number" then val = tonumber(val) end
            return wrap_raw(val)
        end
    },
    ["FFISet"] = {
        Arguments = 3,
        Callback = function(args)
            args[1].Value[args[2].Value] = args[3].Value
        end
    },
    ["FFICallback"] = {
        Arguments = 2,
        Callback = function(args)
            local ctype, fnName = tostring(args[1].Value), tostring(args[2].Value)
            local cb = ffi.cast(ctype, function(...)
                local vals = {...}
                local nbArgs = {}
                for i, v in ipairs(vals) do nbArgs[i] = wrap_raw(v) end
                local r = CallFunction(fnName, nbArgs)
                return type(r) == "table" and r.Value or 0
            end)
            table.insert(CallbackRefs, cb)  -- keep alive
            return { Type = "cdata", Value = cb }
        end
    },
    ["FFICast"] = {
        Arguments = 2,
        Callback = function(args)
            local ctype = tostring(args[1].Value)
            return { Type = "cdata", Value = ffi.cast(ctype, args[2].Value) }
        end
    },

    ["Type"] = {
        Arguments = 1,
        Callback = function(args)
            return { Type = "string", Value = args[1].Type }
        end
    },
    ["Cast"] = {
        Arguments = 2,
        Callback = function(args)
            local To = tostring(args[1].Value)
            local Value = args[2].Value
            if To == "int" then
                local n = tonumber(Value)
                if not n then error("Cannot cast to int: " .. tostring(Value)) end
                return { Type = "int", Value = math.floor(n) }
            end
            if To == "float" then
                return { Type = "float", Value = tonumber(Value) }
            end
            if To == "string" then
                return { Type = "string", Value = tostring(Value) }
            end
            if To == "bool" then
                return { Type = "bool", Value = util.toBoolean(tostring(Value)) }
            end
            return { Type = "string", Value = Value }
        end
    }
}

function RunCommand(name, args)
    local cmd = Language[name]
    if not cmd then error("Unknown command: " .. tostring(name)) end
    if (cmd.Arguments ~= -1) and (cmd.Arguments ~= #args) then
        error("Expected " .. cmd.Arguments .. " arguments for " .. name .. ", got " .. #args)
    end
    return cmd.Callback(args)
end

function SetVariable(name, valTable)
    local existing = FindVariable(name)
    if existing then
        Variables[existing].Value = valTable
    else
        table.insert(Variables, { Name = name, Value = valTable })
    end
end

function ParseValue(v)
    v = v:match("^%s*(.-)%s*$")

    if NilTokens[v] then
        return { Type = "nil", Value = nil }
    end

    if v == "nil" then
        return { Type = "nil", Value = nil }
    end

    if (v:sub(1, 1) == "[") and (v:sub(#v, #v) == "]") then
        local inner = v:sub(2, #v - 1)
        return { Type = "array", Value = ParseArguments(inner) }
    end

    if (v:sub(1, 1) == "'") and (v:sub(#v, #v) == "'") then
        return { Type = "string", Value = v:sub(2, #v - 1) }
    end

    if util.isIntOnly(v) then
        return { Type = "int", Value = tonumber(v) }
    end

    if util.isFloatOnly(v) then
        return { Type = "float", Value = tonumber(v) }
    end

    if util.isBoolean(v) then
        return { Type = "bool", Value = util.toBoolean(v) }
    end

    if FindVariable(v) then
        return Variables[FindVariable(v)].Value
    end

    return ParseExpression(v)
end

function ParseArguments(Arguments)
    if not Arguments or Arguments:match("^%s*$") then return {} end

    local Args = {}
    local current = ""
    local parenDepth = 0
    local bracketDepth = 0
    local inQuote = false

    for i = 1, #Arguments do
        local c = Arguments:sub(i, i)
        if c == "'" then
            inQuote = not inQuote
            current = current .. c
        elseif not inQuote and c == "(" then
            parenDepth = parenDepth + 1
            current = current .. c
        elseif not inQuote and c == ")" then
            parenDepth = parenDepth - 1
            current = current .. c
        elseif not inQuote and c == "[" then
            bracketDepth = bracketDepth + 1
            current = current .. c
        elseif not inQuote and c == "]" then
            bracketDepth = bracketDepth - 1
            current = current .. c
        elseif not inQuote and parenDepth == 0 and bracketDepth == 0 and c == "," then
            table.insert(Args, ParseValue(current:match("^%s*(.-)%s*$")))
            current = ""
        else
            current = current .. c
        end
    end

    if current:match("%S") then
        table.insert(Args, ParseValue(current:match("^%s*(.-)%s*$")))
    end

    return Args
end

local function normalize_type_name(raw_type)
    local t = raw_type:match("^%s*(.-)%s*$")
    if (t:sub(1, 1) == "'" and t:sub(#t, #t) == "'") or
       (t:sub(1, 1) == '"' and t:sub(#t, #t) == '"') then
        t = t:sub(2, #t - 1)
    end
    t = t:lower()
    if t == "null" then
        return "nil"
    end
    return t
end

-- Returns mode ("type" or "value"), guard_src, rest_src, or nil if no guard
local function extract_guard(str)
    str = str:match("^%s*(.-)%s*$")
    if str:sub(1, 1) ~= "<" then
        return nil, nil, str
    end

    local is_type = str:sub(1, 2) == "<<"
    local start_idx = is_type and 3 or 2
    local paren = 0
    local bracket = 0
    local quote = nil

    local i = start_idx
    while i <= #str do
        local c = str:sub(i, i)
        local two = str:sub(i, i + 1)

        if quote then
            if c == quote then
                quote = nil
            end
            i = i + 1
        elseif c == "'" or c == '"' then
            quote = c
            i = i + 1
        elseif c == "(" then
            paren = paren + 1
            i = i + 1
        elseif c == ")" then
            paren = paren - 1
            i = i + 1
        elseif c == "[" then
            bracket = bracket + 1
            i = i + 1
        elseif c == "]" then
            bracket = bracket - 1
            i = i + 1
        elseif is_type and two == ">>" and paren == 0 and bracket == 0 then
            local guard_src = str:sub(start_idx, i - 1)
            local rest_src = str:sub(i + 2):match("^%s*(.-)%s*$")
            if guard_src:match("%S") and rest_src ~= "" then
                return "type", guard_src, rest_src
            end
            break
        elseif not is_type and c == ">" and paren == 0 and bracket == 0 then
            local guard_src = str:sub(start_idx, i - 1)
            local rest_src = str:sub(i + 1):match("^%s*(.-)%s*$")
            if guard_src:match("%S") and rest_src ~= "" then
                return "value", guard_src, rest_src
            end
            break
        else
            i = i + 1
        end
    end

    return nil, nil, str
end

local function values_equal(actual, expected)
    actual = wrap_raw(actual)
    expected = wrap_raw(expected)
    if actual.Type == "float" and expected.Type == "int" then
        return actual.Value == expected.Value
    end
    if actual.Type == "int" and expected.Type == "float" then
        return actual.Value == expected.Value
    end
    return actual.Type == expected.Type and actual.Value == expected.Value
end

local function eval_with_guard(raw, eval_fn)
    local mode, guard_src, rest_src = extract_guard(raw)
    if not mode then
        return eval_fn(raw)
    end

    local actual_val = wrap_raw(eval_fn(rest_src))

    if mode == "type" then
        local expected_type = normalize_type_name(guard_src)
        if actual_val.Type ~= expected_type then
            error(string.format(
                "Type guard failed for <<%s>>%s: expected type '%s', got '%s' (value: %s)",
                guard_src,
                rest_src,
                expected_type,
                actual_val.Type,
                format_value(actual_val)
            ))
        end
        return actual_val
    end

    local expected_val = wrap_raw(ParseValue(guard_src))
    if not values_equal(actual_val, expected_val) then
        error(string.format(
            "Guard failed for <%s>%s: expected %s (%s), got %s (%s)",
            guard_src,
            rest_src,
            format_value(expected_val),
            expected_val.Type,
            format_value(actual_val),
            actual_val.Type
        ))
    end

    return actual_val
end

local function wrap_literals(src)
    local out, i, len = {}, 1, #src
    while i <= len do
        local c = src:sub(i, i)
        if c == '"' then
            local j = i + 1
            while j <= len and src:sub(j, j) ~= '"' do j = j + 1 end
            table.insert(out, "__NB_str(" .. src:sub(i, j) .. ")")
            i = j + 1
        elseif c:match("%d") and not (i > 1 and src:sub(i - 1, i - 1):match("[%w_]")) then
            local num = src:match("^%d+%.?%d*", i)
            table.insert(out, "__NB_num(" .. num .. ")")
            i = i + #num
        elseif c:match("[%a_]") then
            local word = src:match("^[%a_][%w_]*", i)
            if word == "true" or word == "false" then
                table.insert(out, "__NB_bool(" .. word .. ")")
            else
                table.insert(out, word)
            end
            i = i + #word
        else
            table.insert(out, c)
            i = i + 1
        end
    end
    return table.concat(out)
end

function ParseExpression(expr, env)
    expr = expr:match("^%s*(.-)%s*$")

    local mode, guard_src, rest_src = extract_guard(expr)
    if mode then
        local actual_val = ParseExpression(rest_src, env)
        if mode == "type" then
            local expected_type = normalize_type_name(guard_src)
            if actual_val.Type ~= expected_type then
                error(string.format(
                    "Type guard failed for <<%s>>%s: expected type '%s', got '%s' (value: %s)",
                    guard_src,
                    rest_src,
                    expected_type,
                    actual_val.Type,
                    format_value(actual_val)
                ))
            end
            return actual_val
        else
            local expected_val = wrap_raw(ParseValue(guard_src))
            if not values_equal(actual_val, expected_val) then
                error(string.format(
                    "Guard failed for <%s>%s: expected %s (%s), got %s (%s)",
                    guard_src,
                    rest_src,
                    format_value(expected_val),
                    expected_val.Type,
                    format_value(actual_val),
                    actual_val.Type
                ))
            end
            return actual_val
        end
    end

    if (expr:sub(1, 1) == "[") and (expr:sub(#expr, #expr) == "]") then
        return ParseValue(expr)
    end

    local name, rhs = expr:match("^([%a_][%w_]*)%s*=%s*([^=].*)$")
    if name then
        local res = ParseExpression(rhs, env)
        return {
            Type = "assignment",
            Name = name,
            Value = (res.Type == "assignment") and res.Value or res
        }
    end

    local proxy_env = setmetatable({}, {
        __index = function(_, k)
            if NilTokens[k] then
                return nil
            end

            if k == "__NB_num"  then return function(n) return typed(numtype(n), n) end end
            if k == "__NB_str"  then return function(s) return typed("string", s) end end
            if k == "__NB_bool" then return function(b) return typed("bool", b) end end

            local idx = FindVariable(k)
            if idx then
                local var = Variables[idx].Value
                if var.Type == "array" then
                    return setmetatable({}, {
                        __index = function(_, arrIdx)
                            if arrIdx == "Type" then return "array" end
                            if arrIdx == "Value" then return var.Value end
                            local item = var.Value[arrIdx]
                            if item then return item.Value end
                            return nil
                        end,
                        __len = function()
                            return #var.Value
                        end
                    })
                end
                return setmetatable({
                    Type = var.Type,
                    Value = var.Value,
                    __isTypedTable = true
                }, typed_mt)
            end
            if Language[k] then
                return function(...)
                    local count = select("#", ...)
                    local wrapped = {}
                    for i = 1, count do
                        wrapped[i] = wrap_raw(select(i, ...))
                    end
                    local res = RunCommand(k, wrapped)
                    if type(res) == "table" and res.Type ~= nil then
                        res.__isTypedTable = true
                        return setmetatable(res, typed_mt)
                    end
                    return res
                end
            end
            if FindFunction(k) then
                return function(...)
                    local count = select("#", ...)
                    local wrapped = {}
                    for i = 1, count do
                        wrapped[i] = wrap_raw(select(i, ...))
                    end
                    local res = CallFunction(k, wrapped)
                    if type(res) == "table" and res.Type ~= nil then
                        return res.Value
                    end
                    return res
                end
            end
            return env and env[k]
        end,
    })

    local lua_expr = wrap_literals(expr:gsub("'", '"'):gsub("!=", "~="))
    local fn = loadstring("return " .. lua_expr)
    if not fn then error("Bad expression: " .. expr) end
    setfenv(fn, proxy_env)

    local val = fn()
    if type(val) == "table" and val.__isTypedTable then
        val.__isTypedTable = nil
        return val
    end
    return wrap_raw(val)
end

function FindFunction(name)
    for i, v in ipairs(Functions) do
        if v.Name == name then return i end
    end
    return nil
end

function FindVariable(name)
    for i, v in ipairs(Variables) do
        if v.Name == name then return i end
    end
    return nil
end

function CallFunction(name, args)
    local fnIdx = FindFunction(name)
    if not fnIdx then error("Function not found: " .. tostring(name)) end

    local Function = Functions[fnIdx]
    args = args or {}

    if #args ~= #(Function.Params or {}) then
        error("Expected " .. #(Function.Params or {}) .. " arguments, got " .. #args)
    end

    local savedParams = {}
    for i, paramName in ipairs(Function.Params or {}) do
        local existing = FindVariable(paramName)
        if existing then
            savedParams[paramName] = Variables[existing].Value
            Variables[existing].Value = args[i]
        else
            savedParams[paramName] = nil
            table.insert(Variables, { Name = paramName, Value = args[i] })
        end
    end

    local retVal = nil
    for _, bodyLine in ipairs(Function.Body) do
        local ret = ParseLine(bodyLine)
        if type(ret) == "table" and ret.__isReturn then
            retVal = ret.Value
            break
        end
    end

    for _, paramName in ipairs(Function.Params or {}) do
        local idx = FindVariable(paramName)
        if savedParams[paramName] ~= nil then
            Variables[idx].Value = savedParams[paramName]
        elseif idx then
            table.remove(Variables, idx)
        end
    end

    return retVal
end

function RunWhile(block)
    local cond = ParseExpression(block.Condition)
    while ParseExpression(block.Condition).Value == true do
        for _, bodyLine in ipairs(block.Body) do
            local ret = ParseLine(bodyLine)
            if type(ret) == "table" and ret.__isReturn then
                return ret
            end
        end
    end
end

function RunFor(block)
    local startVal = ParseExpression(block.StartExpr).Value
    local endVal   = ParseExpression(block.EndExpr).Value
    local stepVal  = block.StepExpr and ParseExpression(block.StepExpr).Value or 1

    if stepVal == 0 then error("For loop Step cannot be 0") end

    local i = startVal
    while (stepVal > 0 and i <= endVal) or (stepVal < 0 and i >= endVal) do
        local t = (i % 1 == 0) and "int" or "float"
        SetVariable(block.VarName, { Type = t, Value = i })

        for _, bodyLine in ipairs(block.Body) do
            local ret = ParseLine(bodyLine)
            if type(ret) == "table" and ret.__isReturn then
                return ret
            end
        end

        i = i + stepVal
    end
end

function RunIf(block)
    for _, branch in ipairs(block.Branches) do
        if branch.Condition == nil or ParseExpression(branch.Condition).Value == true then
            for _, bodyLine in ipairs(branch.Body) do
                local ret = ParseLine(bodyLine)
                if type(ret) == "table" and ret.__isReturn then
                    return ret
                end
            end
            return
        end
    end
end

local function append_to_block(block, line)
    if block.Type == "If" then
        table.insert(block.Branches[#block.Branches].Body, line)
    else
        table.insert(block.Body, line)
    end
end

local function strip_comments(line)
    local out = {}
    local i = 1
    local len = #line
    local inQuote = nil

    while i <= len do
        local c = line:sub(i, i)
        local two = line:sub(i, i + 1)

        if inQuote then
            table.insert(out, c)
            if c == inQuote then
                inQuote = nil
            end
            i = i + 1
        elseif c == "'" or c == '"' then
            inQuote = c
            table.insert(out, c)
            i = i + 1
        elseif two == "--" or two == "//" or c == ";" then
            break
        else
            table.insert(out, c)
            i = i + 1
        end
    end

    return table.concat(out)
end

function ParseLine(line)
    line = strip_comments(line):match("^%s*(.-)%s*$")
    if line == "" then return end

    line = line:match("^%s*(.-)%s*$")
    if line == "" then return end

    if line:sub(1, 1) == "<" then
        eval_with_guard(line, function(inner)
            return ParseLine(inner)
        end)
        return
    end

    if line:sub(1, 1) == "#" then
        local dir, rest = line:match("^#([%a_][%w_]*)%s*(.-)%s*$")
        if dir == "ifdef" then
            if rest == "" then error("#ifdef requires a macro name") end
            table.insert(PreprocStack, { active = (Defines[rest] ~= nil), hasMatched = (Defines[rest] ~= nil), seenElse = false })
            return
        elseif dir == "ifndef" then
            if rest == "" then error("#ifndef requires a macro name") end
            local cond = (Defines[rest] == nil)
            table.insert(PreprocStack, { active = cond, hasMatched = cond, seenElse = false })
            return
        elseif dir == "elifdef" then
            local top = PreprocStack[#PreprocStack]
            if not top or top.seenElse then error("Unexpected #elifdef") end
            if top.hasMatched then
                top.active = false
            else
                local cond = (Defines[rest] ~= nil)
                top.active = cond
                top.hasMatched = cond
            end
            return
        elseif dir == "elifndef" then
            local top = PreprocStack[#PreprocStack]
            if not top or top.seenElse then error("Unexpected #elifndef") end
            if top.hasMatched then
                top.active = false
            else
                local cond = (Defines[rest] == nil)
                top.active = cond
                top.hasMatched = cond
            end
            return
        elseif dir == "else" then
            local top = PreprocStack[#PreprocStack]
            if not top or top.seenElse then error("Unexpected #else") end
            top.seenElse = true
            top.active = not top.hasMatched
            top.hasMatched = true
            return
        elseif dir == "endif" then
            if #PreprocStack == 0 then error("Unexpected #endif") end
            table.remove(PreprocStack)
            return
        end
    end

    if not is_preproc_active() then return end

    if line:sub(1, 1) == "#" then
        local dir, rest = line:match("^#([%a_][%w_]*)%s*(.-)%s*$")
        if dir == "define" then
            local name, val = rest:match("^([%a_][%w_]*)%s*(.-)%s*$")
            if not name then error("Invalid #define: " .. line) end
            Defines[name] = val
            return
        elseif dir == "undef" or dir == "undefine" then
            local name = rest:match("^([%a_][%w_]*)$")
            if not name then error("Invalid #" .. dir .. ": " .. line) end
            Defines[name] = nil
            return
        elseif dir == "include" then
            local incPath = rest:match("^['\"](.-)['\"]$")
            if not incPath then error("Invalid #include: " .. line) end
            if BlockStack[#BlockStack] then
                error("#include cannot be used inside a Function, If, While, or For block")
            end

            local fullPath = incPath
            if CurrentDir ~= "." and not incPath:match("^[/\\]") and not incPath:match("^%a:[/\\]") then
                fullPath = CurrentDir .. "/" .. incPath
            end

            local normPath = fullPath:gsub("\\", "/")
            if not IncludedFiles[normPath] then
                IncludedFiles[normPath] = true
                ParseFile(fullPath)
            end
            return
        else
            error("Unknown directive: #" .. tostring(dir))
        end
    end

    line = expand_defines(line)

    local BySpace = util.split(line, " ")
    local Command = BySpace[1]
    local ArgumentsString = table.concat(BySpace, " ", 2)
    local currentBlock = BlockStack[#BlockStack]

    if currentBlock then
        if Command == "Function" then
            error("Cannot define a function inside of another block")
        elseif Command == "While" then
            table.insert(BlockStack, { Type = "While", Condition = ArgumentsString, Body = {} })
            return
        elseif Command == "For" then
            local var, startE, endE, stepE = ArgumentsString:match("^([%a_][%w_]*)%s*=%s*(.-)%s+To%s+(.-)%s+Step%s+(.+)$")
            if not var then
                var, startE, endE = ArgumentsString:match("^([%a_][%w_]*)%s*=%s*(.-)%s+To%s+(.+)$")
            end
            if not var then error("Invalid For syntax: " .. line) end
            table.insert(BlockStack, { Type = "For", VarName = var, StartExpr = startE, EndExpr = endE, StepExpr = stepE, Body = {} })
            return
        elseif Command == "If" then
            table.insert(BlockStack, {
                Type = "If",
                Branches = { { Condition = ArgumentsString, Body = {} } }
            })
            return
        elseif Command == "ElseIf" then
            if currentBlock.Type ~= "If" then error("ElseIf without matching If") end
            table.insert(currentBlock.Branches, { Condition = ArgumentsString, Body = {} })
            return
        elseif Command == "Else" then
            if currentBlock.Type ~= "If" then error("Else without matching If") end
            table.insert(currentBlock.Branches, { Condition = nil, Body = {} })
            return
        elseif Command == "End" then
            local finished = table.remove(BlockStack)
            local parent = BlockStack[#BlockStack]

            if parent then
                if finished.Type == "While" then
                    append_to_block(parent, "While " .. finished.Condition)
                    for _, innerLine in ipairs(finished.Body) do append_to_block(parent, innerLine) end
                elseif finished.Type == "For" then
                    local header = "For " .. finished.VarName .. " = " .. finished.StartExpr .. " To " .. finished.EndExpr
                    if finished.StepExpr then header = header .. " Step " .. finished.StepExpr end
                    append_to_block(parent, header)
                    for _, innerLine in ipairs(finished.Body) do append_to_block(parent, innerLine) end
                elseif finished.Type == "If" then
                    for idx, branch in ipairs(finished.Branches) do
                        if idx == 1 then
                            append_to_block(parent, "If " .. branch.Condition)
                        elseif branch.Condition ~= nil then
                            append_to_block(parent, "ElseIf " .. branch.Condition)
                        else
                            append_to_block(parent, "Else")
                        end
                        for _, innerLine in ipairs(branch.Body) do append_to_block(parent, innerLine) end
                    end
                end
                append_to_block(parent, "End")
            else
                if finished.Type == "Function" then
                    table.insert(Functions, { Name = finished.Name, Params = finished.Params, Body = finished.Body })
                elseif finished.Type == "While" then
                    return RunWhile(finished)
                elseif finished.Type == "For" then
                    return RunFor(finished)
                elseif finished.Type == "If" then
                    return RunIf(finished)
                end
            end
            return
        else
            append_to_block(currentBlock, line)
            return
        end
    end

    if Command == "Return" then
        return { __isReturn = true, Value = ParseValue(ArgumentsString) }
    elseif line:match("^%s*[%a_][%w_]*%s*%b()$") then
        local funcName, rawArgs = line:match("^%s*([%a_][%w_]*)%s*%((.*)%)%s*$")
        local args = ParseArguments(rawArgs)
        if Language[funcName] then
            return RunCommand(funcName, args)
        else
            return CallFunction(funcName, args)
        end
    elseif Language[Command] then
        local args = ParseArguments(ArgumentsString)
        return RunCommand(Command, args)
    elseif Command == "Function" then
        local FunctionName, rawParams = ArgumentsString:match("^([%a_][%w_]*)%s*%((.*)%)")
        local params = {}
        if rawParams and rawParams:match("%S") then
            for _, p in ipairs(util.split(rawParams, ",")) do
                table.insert(params, p:match("^%s*(.-)%s*$"))
            end
        end
        table.insert(BlockStack, { Type = "Function", Name = FunctionName, Params = params, Body = {} })
    elseif Command == "While" then
        table.insert(BlockStack, { Type = "While", Condition = ArgumentsString, Body = {} })
    elseif Command == "For" then
        local var, startE, endE, stepE = ArgumentsString:match("^([%a_][%w_]*)%s*=%s*(.-)%s+To%s+(.-)%s+Step%s+(.+)$")
        if not var then
            var, startE, endE = ArgumentsString:match("^([%a_][%w_]*)%s*=%s*(.-)%s+To%s+(.+)$")
        end
        if not var then error("Invalid For syntax: " .. line) end
        table.insert(BlockStack, { Type = "For", VarName = var, StartExpr = startE, EndExpr = endE, StepExpr = stepE, Body = {} })
    elseif Command == "If" then
        table.insert(BlockStack, {
            Type = "If",
            Branches = { { Condition = ArgumentsString, Body = {} } }
        })
    elseif Command == "Variable" then
        local expr = ParseExpression(ArgumentsString)
        if expr.Type == "assignment" then
            SetVariable(expr.Name, expr.Value)
        end
    elseif line:match("^%s*([%a_][%w_]*)%s*%b[]%s*=[^=]") then
        local arrName, idxExpr, valExpr = line:match("^%s*([%a_][%w_]*)%s*%[(.-)%]%s*=%s*(.+)$")
        local varIdx = FindVariable(arrName)
        if not varIdx or Variables[varIdx].Value.Type ~= "array" then
            error("Not an array: " .. tostring(arrName))
        end
        local index = ParseExpression(idxExpr).Value
        Variables[varIdx].Value.Value[index] = ParseValue(valExpr)
    elseif line:match("^%s*[%a_][%w_]*%s*=[^=]") then
        local expr = ParseExpression(line)
        if expr.Type == "assignment" then
            SetVariable(expr.Name, expr.Value)
        end
    end
end

function ParseFile(filename)
    local f = io.open(filename, "r")
    if f then
        f:close()
        local prevDir = CurrentDir
        CurrentDir = filename:match("^(.*)[/\\][^/\\]+$") or "."

        local normPath = filename:gsub("\\", "/")
        IncludedFiles[normPath] = true

        for line in io.lines(filename) do
            ParseLine(line)
        end

        CurrentDir = prevDir
    else
        error("File not found: " .. tostring(filename))
    end
end

return {
    getVariable = function(name)
        return FindVariable(name)
    end,
    getFunction = function(name)
        return FindFunction(name)
    end,
    getLanguageFunction = function(name)
        return Language[name]
    end,
    getDefine = function(name)
        return Defines[name]
    end,

    --------------------------------------------------------------------------------

    createValue = function(type, value)
        return { Type = type, Value = value }
    end,
    createArray = function(values)
        return { Type = "array", Value = values }
    end,
    getValue = function(valTable)
        return valTable.Value
    end,
    getType = function(valTable)
        return valTable.Type
    end,

    --------------------------------------------------------------------------------

    setVariable = function(name, valTable)
        SetVariable(name, valTable)
    end,
    setFunction = function(name, params, body)
        table.insert(Functions, { Name = name, Params = params, Body = body })
    end,
    setLanguageFunction = function(name, argsCount, callback)
        Language[name] = { Arguments = argsCount, Callback = callback }
    end,
    setDefine = function(name, value)
        Defines[name] = value
    end,

    --------------------------------------------------------------------------------

    callFunction = function(name, args)
        return RunCommand(name, args)
    end,
    callLanguageFunction = function(name, args)
        return RunCommand(name, args)
    end,

    --------------------------------------------------------------------------------

    runFile = function(filename)
        ParseFile(filename)
    end,

    runString = function(code)
        for line in code:gmatch("[^\n]+") do
            ParseLine(line)
        end
    end
}