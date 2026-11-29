local API = require("./NotBasic")

local filename = arg[1]
if not filename then
    print("Usage: luajit main.lua <file.nbasic>")
    os.exit(1)
end
local ok, err = xpcall(function()
    API.runFile(filename)
end, function(e)
    return debug.traceback(tostring(e), 2)
end)

if not ok then
    print(err)
    os.exit(1)
end