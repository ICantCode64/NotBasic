local API = require("./NotBasic")

local filename = arg[1]
if not filename then
    print("Usage: luajit main.lua <file.nbasic>")
    os.exit(1)
end
API.runFile(filename)