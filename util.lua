local util = {}

function util.split(inputstr, sep)
  if sep == nil then
    sep = "%s"
  end
  local t = {}
  for str in string.gmatch(inputstr, "([^"..sep.."]+)") do
    table.insert(t, str)
  end
  return t
end

function util.isIntOnly(str)
    if type(str) ~= "string" then return false end
    return str:match("^%s*[+-]?%d+%s*$") ~= nil
end

function util.isFloatOnly(str)
    if type(str) ~= "string" or str:match("^%s*0[xX]") then return false end
    local n = tonumber(str)
    return n ~= nil and not util.isIntOnly(str)
end

function util.toBoolean(str)
    return str:match("^%s*(.-)%s*$"):lower() == "true"
end

function util.isBoolean(str)
    if type(str) ~= "string" then return false end
    local trimmed = str:match("^%s*(.-)%s*$"):lower()
    return trimmed == "true" or trimmed == "false"
end

function util.pretty_print(tbl, indent, seen)
    indent = indent or 0
    seen = seen or {}

    if type(tbl) ~= "table" then
        print(type(tbl) == "string" and string.format("%q", tbl) or tostring(tbl))
        return
    end

    if seen[tbl] then
        print(string.rep("  ", indent) .. "*cycle* (" .. tostring(tbl) .. ")")
        return
    end
    seen[tbl] = true

    local pad = string.rep("  ", indent)
    local inner_pad = string.rep("  ", indent + 1)

    print("{")
    for k, v in pairs(tbl) do
        local key_str = type(k) == "string" and k:match("^[%a_][%w_]*$") and k
            or "[" .. (type(k) == "string" and string.format("%q", k) or tostring(k)) .. "]"

        if type(v) == "table" then
            io.write(inner_pad .. key_str .. " = ")
            util.pretty_print(v, indent + 1, seen)
        else
            local val_str = type(v) == "string" and string.format("%q", v) or tostring(v)
            print(inner_pad .. key_str .. " = " .. val_str .. ",")
        end
    end
    print(pad .. "}" .. (indent > 0 and "," or ""))
end

return util