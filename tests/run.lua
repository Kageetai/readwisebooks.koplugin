package.path = "./?.lua;" .. package.path
local total = 0
local function test(name, fn)
    fn()
    total = total + 1
    print("ok " .. total .. " - " .. name)
end
local function equal(actual, expected)
    assert(actual == expected, tostring(actual) .. " ~= " .. tostring(expected))
end
require("tests/http")(test, equal)
require("tests/upload")(test, equal)
require("tests/migration")(test, equal)
require("tests/worker")(test, equal)
require("tests/settings")(test, equal)
require("tests/plugin")(test, equal)
require("tests/history")(test, equal)
require("tests/source")(test, equal)
require("tests/sqlite")(test, equal)
require("tests/sync")(test, equal)
require("tests/status")(test, equal)
print("Passed " .. total .. " tests")
