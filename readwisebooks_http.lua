local JSON = require("json")
local https = require("ssl.https")
local http = require("socket.http")
local socketutil = require("socketutil")
local ltn12 = require("ltn12")

local HTTP = {}
local HOST = "readwise.io"

local function verifiedConnection(expected_host)
    return function()
    local connection = https.tcp{
        verify = "peer",
        cafile = "data/ca-bundle.crt",
    }()
    local connect = connection.connect
    function connection:connect(host, port)
        if host ~= expected_host then return nil, "Unexpected TLS host" end
        local ok, err = connect(self, host, port)
        if not ok then return nil, err end
        -- Stable KOReader's LuaSec checks trust but does not check the hostname.
        local certificate = self:getpeercertificate()
        local san = certificate and (certificate:extensions() or {})["2.5.29.17"]
        for _, name in ipairs(san and san.dNSName or {}) do
            name = name:lower()
            if name == expected_host or (expected_host=="readwise-assets.s3.amazonaws.com" and name=="*.s3.amazonaws.com") then return 1 end
        end
        self:close()
        return nil, "TLS certificate hostname mismatch"
    end
    return connection
    end
end

function HTTP.request(token, method, path, payload)
    if type(token) ~= "string" or token == "" or token:find("[%s%c]") then
        return nil, "Enter a valid Readwise access token first."
    end
    if http.PROXY then return nil, "HTTPS proxy is unsupported. Disable KOReader's HTTP proxy for this test." end
    local base = "https://readwise.io/books/api/v1"
    if path:sub(1, #base + 1) == base .. "/" then path = path:sub(#base + 1) end
    local route = path:match("^([^?]+)")
    local allowed=(route=="/books" or route=="/sessions")
        and (method=="GET" or method=="POST" or method=="PATCH" or (method=="DELETE" and route=="/sessions"))
        or route=="/uploads" and (method=="GET" or method=="POST")
        or route=="/uploads/complete" and method=="POST"
    if not allowed or path:find("[%s%c#]") then
        return nil, "Invalid Readwise API request."
    end
    local headers = {
        Authorization = "Token " .. token,
        Accept = "application/json",
    }
    local body
    if payload then
        body = JSON.encode(payload)
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#body)
    end
    local chunks, size, limit_error = {}, 0, nil
    local started = os.time()
    local function sink(chunk)
        if os.time() - started >= 15 then
            limit_error = "Readwise response exceeded the time limit. Retry on a stable connection."
        elseif chunk then
            size = size + #chunk
            if size > 2 * 1024 * 1024 then limit_error = "Readwise response exceeded the 2 MiB limit." end
        end
        if limit_error then return nil, limit_error end
        if chunk then chunks[#chunks + 1] = chunk end
        return 1
    end
    local previous_block, previous_total = socketutil.block_timeout, socketutil.total_timeout
    socketutil:set_timeout(5, 15)
    local ok, success, status, response_headers = pcall(http.request, {
        url = base .. path,
        method = method,
        headers = headers,
        source = body and ltn12.source.string(body),
        sink = sink,
        redirect = false,
        create = verifiedConnection(HOST),
    })
    socketutil:set_timeout(previous_block, previous_total)
    if limit_error then return nil, limit_error end
    if not ok or not success or not tonumber(status) then
        return nil, "Network or TLS request failed or timed out. Check Wi-Fi, device time, and KOReader certificates."
    end
    status = tonumber(status)
    if status == 401 or status == 403 then
        return nil, "Authentication failed (HTTP " .. status .. "). Check your access token and Readwise Books access.", status
    elseif status == 429 then
        return nil, "Readwise rate limit (HTTP 429). Wait before retrying.", status, tonumber(response_headers and response_headers["retry-after"])
    elseif status ~= 200 then
        return nil, "Readwise returned HTTP " .. status .. ". Redirects are not followed.", status
    end
    local content_type = response_headers and response_headers["content-type"] or ""
    if not content_type:find("application/json", 1, true) then return nil, "Readwise returned a non-JSON response." end
    local decoded, value = pcall(JSON.decode, table.concat(chunks))
    if not decoded or type(value) ~= "table" or not JSON.util.IsArray(value.results)
        or (method == "GET" and value.next ~= JSON.util.null and type(value.next) ~= "string") then
        return nil, "Readwise returned an invalid Books response."
    end
    return value
end

function HTTP.putFile(path,record)
    if http.PROXY then return nil,"HTTPS proxy is unsupported. Disable KOReader's HTTP proxy before uploading." end
    local url,headers,fileinfo=record.upload_url,record.upload_headers,record.file
    if type(url)~="string" or not url:match("^https://readwise%-assets%.s3%.amazonaws%.com/[^%s%c#]+$")
        or type(headers)~="table" or type(fileinfo)~="table" or type(fileinfo.size)~="number"
        or fileinfo.size<1 or fileinfo.size>500000000 or fileinfo.size%1~=0 or type(fileinfo.digest)~="string"
        or headers["Content-Type"]~="application/epub+zip" or headers["Content-Length"]~=tostring(fileinfo.size) then
        return nil,"Readwise returned an unsupported EPUB upload destination or headers."
    end
    for name in pairs(headers) do
        if name~="Content-Type" and name~="Content-Length" then return nil,"Readwise returned unsupported upload headers." end
    end
    local file=io.open(path,"rb")
    if not file then return nil,"Could not open the EPUB file for reading." end
    if file:seek("end")~=fileinfo.size or not file:seek("set",0) then
        file:close();return nil,"The EPUB file changed before transfer. Saved upload is kept."
    end
    local hash=require("ffi/sha2").sha256()
    local started,total,response_size,source_error,response_error=os.time(),0,0,nil,nil
    local function source()
        if os.time()-started>=600 then source_error="time limit";return nil,source_error end
        local chunk,err=file:read(math.min(65536,fileinfo.size-total+1))
        if chunk then
            total=total+#chunk
            if total>fileinfo.size then source_error="changed";return nil,source_error end
            hash(chunk)
        elseif err or total~=fileinfo.size then source_error="read error";return nil,source_error end
        return chunk
    end
    local function sink(chunk)
        if chunk then response_size=response_size+#chunk end
        if response_size>2*1024*1024 or os.time()-started>=600 then
            response_error="Upload response exceeded its limit. Saved upload is kept."
            return nil,response_error
        end
        return 1
    end
    local previous_block,previous_total=socketutil.block_timeout,socketutil.total_timeout
    socketutil:set_timeout(10,600)
    local ok,success,status=pcall(http.request,{
        url=url,method="PUT",headers={ ["Content-Type"]=headers["Content-Type"],["Content-Length"]=headers["Content-Length"] },
        source=source,sink=sink,redirect=false,create=verifiedConnection("readwise-assets.s3.amazonaws.com"),
    })
    socketutil:set_timeout(previous_block,previous_total)
    local closed=file:close()
    if response_error then return nil,response_error end
    if source_error or not closed or total~=fileinfo.size or hash()~=fileinfo.digest then
        return nil,"The EPUB changed or could not be read completely. Saved upload is kept; completion was not sent."
    end
    if not ok or not success or (tonumber(status)~=200 and tonumber(status)~=204) then
        return nil,"EPUB transfer failed or timed out. Choose Upload current EPUB again to check the saved upload."
    end
    return true
end

function HTTP.probe(token)
    local value, err = HTTP.request(token, "GET", "/books?limit=1")
    if not value then return nil, err end
    return true
end

return HTTP
