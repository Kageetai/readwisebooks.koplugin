local Upload={}
Upload.__index=Upload
local function id(value) return type(value)=="number" and value>0 and value%1==0 end
local function valid(upload,expected)
    return type(upload)=="table" and id(upload.id) and (not expected or upload.id==expected)
        and ({pending=true,processing=true,ready=true,failed=true})[upload.upload_status]
        and (upload.upload_status~="ready" or (type(upload.book)=="table" and id(upload.book.id)))
end
local function expired(upload,record)
    local expires=upload.expires_at or record.expires_at
    return type(expires)~="string" or expires<=os.date("!%Y-%m-%dT%H:%M:%SZ")
end

function Upload.inspect(path)
    if type(path)~="string" or not path:lower():match("%.epub$") then
        return nil,"Open an EPUB file before uploading. Other formats are unsupported."
    end
    local name=path:match("([^/]+)$")
    if not name or #name>255 or name:find("%c") then return nil,"The EPUB filename is invalid or too long." end
    local file=io.open(path,"rb")
    if not file then return nil,"Could not open the EPUB file for reading." end
    local size=file:seek("end")
    if not size or size<1 or size>500000000 then file:close();return nil,"The EPUB must be between 1 byte and 500 MB." end
    file:seek("set",0)
    local hash=require("ffi/sha2").sha256()
    local total,err=0
    while true do
        local chunk,read_error=file:read(65536)
        if not chunk then err=read_error;break end
        total=total+#chunk;hash(chunk)
        if total>size then err="changed";break end
    end
    local closed=file:close()
    if err or not closed or total~=size then return nil,"Could not read the EPUB completely; the file may have changed." end
    return {file_name=name:sub(1,-6)..".epub",size=size,digest=hash()}
end

function Upload.new(state,request,put,save,inspect)
    state.epub_uploads=state.epub_uploads or {}
    return setmetatable({state=state,request=request,put=put,save=save,inspect=inspect or Upload.inspect},Upload)
end

function Upload:checkEdition(file,bookkey,props,confirmation)
    local mapped=(self.state.maps or {})[bookkey]
    if not mapped then return true end
    if not id(mapped) then return nil,"The reading-sync link is invalid. Check it before uploading." end
    local response,err=self.request("GET","/books?ids="..mapped)
    if not response then return nil,err end
    local books=response.results
    if type(books)~="table" or #books~=1 or type(books[1])~="table" or books[1].id~=mapped or books[1].status=="deleted" then
        return nil,"Could not check the linked reading-sync book. Check its link before uploading."
    end
    local normalize=require("readwisebooks_sync").normalizeISBN
    local product=books[1].product
    local remote=type(product)=="table" and normalize(product.isbn) or nil
    local isbns,seen={},{}
    local function add(value)
        if type(value)~="string" then return end
        for line in value:gmatch("[^\r\n]+") do
            line=line:gsub("^%s*[Uu][Rr][Nn]:",""):gsub("^%s*[Ii][Ss][Bb][Nn]%s*:?%s*","")
            local isbn=normalize(line)
            if isbn and not seen[isbn] then seen[isbn]=true;isbns[#isbns+1]=isbn end
        end
    end
    props=props or (self.state.meta or {})[bookkey] or {}
    add(props.isbn);add(props.identifiers);table.sort(isbns)
    if #isbns==1 and remote==isbns[1] then return true end
    -- Approval applies only to these bytes, identifiers and linked remote edition.
    local expected=require("json").encode({file.digest,mapped,remote or "",isbns})
    if confirmation==expected then return true end
    local reason=#isbns>1 and "The EPUB contains conflicting ISBNs."
        or (#isbns==0 or not remote) and "The EPUB and linked edition ISBNs could not be compared."
        or "The EPUB ISBN differs from the linked edition."
    return nil,reason.."\n\nEPUB ISBNs: "..(#isbns>0 and table.concat(isbns,", ") or "unavailable")
        .."\nLinked book ISBN: "..(remote or "unavailable")
        .."\n\nUploading may create a separate edition in Readwise Books. Your existing reading-sync link and history will be kept.",expected
end

function Upload:run(path,bookkey,restart,props,confirmation)
    local file,err=self.inspect(path)
    if not file then return nil,err end
    local record=self.state.epub_uploads[path]
    if record and (record.file.digest~=file.digest or record.file.size~=file.size or record.file.file_name~=file.file_name) then
        return nil,"The EPUB file changed since its saved upload. Restore the original file to recover that upload."
    end
    if record and not record.id and not restart then
        return nil,"The earlier upload start was not confirmed. No file or completion was sent to that slot.",true
    end
    local upload
    if record and record.id then
        local response,message=self.request("GET","/uploads?ids="..record.id)
        if not response then return nil,message end
        if #response.results==0 then
            -- A completion may have succeeded even when its response was lost.
            if record.stage=="completing" or record.stage=="ready" then
                return nil,"Saved upload is missing. Its completion is uncertain; check Readwise before uploading again."
            end
            if not restart then return nil,"The unfinished upload is no longer available.",true end
            record=nil
        elseif #response.results~=1 or not valid(response.results[1],record.id) then
            return nil,"Readwise returned an invalid upload status. Saved work is kept."
        else
            upload=response.results[1]
            if upload.upload_status=="failed" then
                if not restart then return nil,"Readwise could not process this EPUB. Check the file before starting a fresh upload.",true end
                record,upload=nil,nil
            elseif upload.upload_status=="pending" and record.stage=="putting" and expired(upload,record) then
                if not restart then return nil,"The upload URL expired before its file transfer was verified.",true end
                record,upload=nil,nil
            end
        end
    end
    if not record or not record.id then
        local checked,message,approval=self:checkEdition(file,bookkey,props,confirmation)
        if not checked then return nil,message,false,approval end
        -- A lost create response has no file PUT or completion, so only an empty slot can exist.
        record={file=file,stage="creating"}
        self.state.epub_uploads[path]=record;self.save()
        local response,message=self.request("POST","/uploads",{items={{file_name=file.file_name,size=file.size}}})
        if not response then return nil,message end
        local item=response.results[1]
        if #response.results~=1 or type(item)~="table" or item.status~="created" or not valid(item.upload)
            or item.upload.upload_status~="pending" then return nil,"Readwise could not start the EPUB upload. Try again later." end
        upload=item.upload
        record.id,record.upload_url,record.upload_headers=upload.id,item.upload_url,item.upload_headers
        record.expires_at,record.stage=upload.expires_at,"putting"
        self.save()
    end
    if upload.upload_status=="pending" then
        if record.stage=="putting" then
            if expired(upload,record) then return nil,"The upload URL expired before its file transfer was verified.",true end
            self.save()
            local ok,message=self.put(path,record)
            if not ok then return nil,message end
            record.stage="uploaded";self.save()
        end
        -- Complete is idempotent and can recover a PUT whose response was lost.
        record.stage="completing";self.save()
        local response,message=self.request("POST","/uploads/complete",{items={{id=record.id}}})
        if not response then return nil,message end
        local item=response.results[1]
        if #response.results~=1 or type(item)~="table" or (item.status~="processing" and item.status~="existing")
            or not valid(item.upload,record.id) then
            return nil,"Readwise could not confirm completion. Saved upload is kept; check it again from Upload current EPUB."
        end
        upload=item.upload
    end
    for _=1,10 do
        if upload.upload_status~="processing" then break end
        local response,message=self.request("GET","/uploads?ids="..record.id)
        if not response then return nil,message end
        if #response.results~=1 or not valid(response.results[1],record.id) then
            return nil,"Readwise returned an invalid upload status. Saved work is kept."
        end
        upload=response.results[1]
    end
    if upload.upload_status=="ready" then
        record.stage,record.book_id,record.upload_url,record.upload_headers="ready",upload.book.id,nil,nil
        self.save()
        local mapped=(self.state.maps or {})[bookkey]
        local message="EPUB uploaded to Readwise Books."
        if mapped and mapped~=record.book_id then
            message=message.." Reading sync still uses its existing book. Use Manage duplicates or Group with another book in Readwise to merge the copies."
        end
        return message
    elseif upload.upload_status=="failed" then
        return nil,"Readwise could not process this EPUB. Check the file before starting a fresh upload.",true
    end
    return "Readwise is still processing the EPUB. Choose Upload current EPUB again to check; no new file will be sent."
end

return Upload
