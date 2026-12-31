local H = require("readwisebooks_history")
local JSON = require("json")
local Sync = {}
Sync.__index = Sync

local function text(s)
    return type(s) == "string" and s:gsub("%z", ""):gsub("%s+", " "):match("^%s*(.-)%s*$"):lower() or ""
end
local function value(v) if v ~= JSON.util.null then return v end end
local function isbn(s)
    if type(s) ~= "string" then return end
    s = s:gsub("[%s%-]", ""):upper()
    if #s == 10 and s:match("^%d%d%d%d%d%d%d%d%d[%dX]$") then
        local checksum=0
        for i=1,10 do checksum=checksum+(s:sub(i,i)=="X" and 10 or tonumber(s:sub(i,i)))*(11-i) end
        if checksum%11~=0 then return end
        local base, sum = "978" .. s:sub(1,9), 0
        for i=1,12 do sum = sum + tonumber(base:sub(i,i)) * (i%2==0 and 3 or 1) end
        return base .. ((10-sum%10)%10)
    end
    if #s == 13 and s:match("^%d+$") then
        local checksum=0
        for i=1,13 do checksum=checksum+tonumber(s:sub(i,i))*(i%2==0 and 3 or 1) end
        if checksum%10==0 then return s end
    end
end
local function matches(meta, book)
    local product = value(book.product)
    if isbn(meta.isbn) and product and isbn(product.isbn) == isbn(meta.isbn) then return true end
    return text(meta.title) ~= "" and text(meta.title) == text(book.title) and text(meta.authors) == text(book.author)
end
local function titleWords(title)
    return text(type(title)=="string" and title:gsub("&"," and "):gsub("%p"," ") or "")
end
local function likelyMatch(meta,book)
    local author=text(meta.authors)
    if author=="" or author=="n/a" or author=="unknown" or author~=text(book.author) then return false end
    local title,other=titleWords(meta.title),titleWords(book.title)
    if title=="" or other=="" then return false end
    if title==other then return true end
    local base=type(meta.title)=="string" and meta.title:match("^(.-):")
    local other_base=type(book.title)=="string" and book.title:match("^(.-):")
    return (base and titleWords(base)==other) or (other_base and titleWords(other_base)==title) or false
end
local function utc(t) return os.date("!%Y-%m-%dT%H:%M:%SZ",t) end

function Sync.new(state, source, request, persist, model)
    for _, key in ipairs{ "acks", "ack_sources", "maps", "creates", "meta", "manifests", "completions", "readthroughs", "errors", "excluded" } do state[key] = state[key] or {} end
    source.book_keys=H.bookKeys(state)
    source.excluded=state.excluded
    source.history_start=state.history_start or 0
    local device
    if type(model)=="string" and #model<=100 and model:find("%S") and not model:find("%c") then device={model=model} end
    local self = setmetatable({state=state,source=source,request=request,persist=persist,device=device},Sync)
    self:begin()
    return self
end
function Sync:save() self.persist() end
function Sync:rescan()
    self.cursor,self.scan_done,self.pending=nil,false,nil
    self.scan_revision=nil
    self.check_complete=false
    self.in_range={}
end
function Sync:begin(retry_parts)
    self.retry_uncertain={}
    for _,part in ipairs(retry_parts or {}) do
        if part.uncertain and not part.id and self:included(part.book,part.start) then self.retry_uncertain[part]=true end
    end
    self.books, self.by_id, self.sessions, self.choices, self.held = {}, {}, {}, {}, {}
    self.library_next, self.library_done = "/books?limit=500",false
    self:rescan()
    self.delay, self.last_error = .1,nil
    self.state.errors={}
end

function Sync:included(book,time)
    return not self.state.excluded[book] and H.inRange(time,self.state.history_start)
end

function Sync:completionIncluded(event)
    return self.state.auto_finished_status~=false and self:included(event.book,event.time)
end

function Sync:historyLabel()
    if not self.state.history_range then return "Not chosen" end
    if not self.state.history_start or self.state.history_start==0 then return "Entire history" end
    return "From "..os.date("%Y-%m-%d %H:%M",self.state.history_start)
end

function Sync:historyStart(mode,now)
    local days=({future=0,["30days"]=30,["365days"]=365,all=false})[mode]
    assert(days~=nil,"Invalid history range")
    if self.state.history_range==mode and type(self.state.history_start)=="number" then
        return self.state.history_start
    end
    now=now or os.time()
    assert(type(now)=="number" and now>0 and now%1==0,"Invalid history start")
    return mode=="all" and 0 or math.max(0,now-days*86400)
end

function Sync:setHistoryRange(mode,now)
    local start=self:historyStart(mode,now)
    if self.state.history_range==mode and self.state.history_start==start then return end
    self.state.history_range=mode
    self.state.history_start=start
    self.source.history_start=self.state.history_start
    self.clean_scan=nil
    self.state.errors,self.choices,self.retry_uncertain={},{},{}
    self:rescan()
    self:save()
end

function Sync:planningInputs()
    local used,boundaries={},{}
    for key,v in pairs(self.state.acks) do used[key]=v end
    for _,manifest in ipairs(self.state.manifests) do
        for _,row in ipairs(manifest.rows) do used[row.key]=true end
    end
    for _,event in ipairs(self.state.completions) do
        boundaries[event.book]=boundaries[event.book] or {}
        table.insert(boundaries[event.book],event.time)
    end
    for book,reads in pairs(self.state.readthroughs) do
        boundaries[book]=boundaries[book] or {}
        for _,read in ipairs(reads) do table.insert(boundaries[book],read.start) end
    end
    -- Navigation splits sessions without starting a reread or changing shelf dates.
    for book,jumps in pairs(self.state.jumps or {}) do
        boundaries[book]=boundaries[book] or {}
        for _,time in ipairs(jumps) do table.insert(boundaries[book],time) end
    end
    return used,boundaries
end

function Sync:historyEstimator(source,cutoffs,now)
    local used,boundaries=self:planningInputs()
    local counts,cursor={},nil
    local excluded=self.state.excluded
    for mode,since in pairs(cutoffs) do
        counts[mode]=0
        for _,manifest in ipairs(self.state.manifests) do
            for _,part in ipairs(manifest.parts) do
                if not part.id and not excluded[part.book] and H.inRange(part.start,since) and part.finish<=now then
                    counts[mode]=counts[mode]+1
                end
            end
        end
    end
    return function()
        local rows,err,next_cursor,done=source:scan(cursor)
        if not rows then return nil,err end
        cursor=next_cursor
        for _,row in ipairs(rows) do
            local acknowledged=self.state.ack_sources[row.source_key]
            if row.identity_error or (acknowledged and acknowledged~=row.key) then row.context=true end
        end
        for mode,since in pairs(cutoffs) do
            local manifest=H.plan(rows,used,self.gap or 30,boundaries,excluded,since)
            for _,part in ipairs(manifest.parts) do
                if part.finish<=now then counts[mode]=counts[mode]+1 end
            end
        end
        if done then return counts end
        return false
    end
end

local function friendlyIssue(err)
    err=tostring(err or "")
    local messages={
        {"Backwards navigation","Earlier-page reading can now sync. Choose Sync now to check it."},
        {"Missing native title/author","Missing title or author. Fix the book details, then retry."},
        {"Choose the destination","Choose the matching book in Resolve books."},
        {"Uncertain book creation","The new book wasn't confirmed. Use Retry failed items to check safely."},
        {"Uncertain or overlapping","An upload wasn't confirmed or may already exist. Use Retry failed items to check safely."},
        {"outcome is uncertain","An upload wasn't confirmed. Use Retry failed items to check safely."},
        {"in the future","Reading dates are in the future. Check the device clock, then retry."},
        {"deleted or changed","Reading history changed. This reading is kept for review."},
        {"native row changed","Reading history changed. This reading is kept for review."},
        {"missing or changed","Reading history changed. This reading is kept for review."},
        {"identity","The saved book link needs review. Reading has been kept."},
        {"identities","The saved book link needs review. Reading has been kept."},
        {"denominator","Reading positions are missing or inconsistent. This reading is kept for review."},
        {"fractions","Reading positions are missing or inconsistent. This reading is kept for review."},
        {"Overlapping source","Some reading times overlap. This reading is kept for review."},
        {"missing or deleted","The linked book is missing. Check your Readwise account and book."},
        {"Book creation","Readwise couldn't add the book. Check its details, then retry."},
        {"Completion","The finished date couldn't sync. Use Retry failed items."},
        {"shelf update","The reading status couldn't sync. Use Retry failed items."},
        {"429","Readwise asked us to slow down. Waiting before retrying."},
        {"timed out","Couldn't reach Readwise. Check Wi-Fi, then retry."},
        {"offline","Couldn't reach Readwise. Check Wi-Fi, then retry."},
        {"token","Check your Readwise access token, then retry."},
        {"saved","Couldn't save sync progress. Check free space, then retry."},
        {"storage","Couldn't save sync progress. Check free space, then retry."},
        {"native statistics","Reading history is unavailable. Check Reading statistics, then retry."},
    }
    for _,item in ipairs(messages) do if err:find(item[1],1,true) then return item[2] end end
    return "This item couldn't sync. Use Retry failed items; your reading is kept."
end

function Sync:status(context)
    context=context or {}
    local held,pending,completions={},0,0
    local active_books={}
    for book in pairs(self.in_range or {}) do active_books[book]=true end
    for _,manifest in ipairs(self.state.manifests) do for _,part in ipairs(manifest.parts) do
        if self:included(part.book,part.start) then active_books[part.book]=true end
    end end
    for _,event in ipairs(self.state.completions) do if self:completionIncluded(event) then active_books[event.book]=true end end
    local function hold(book,reason)
        if self.state.excluded[book] or ((self.state.history_start or 0)>0 and not active_books[book]) then return end
        held[book]=held[book] or {title=(self.state.meta[book] or {}).title or "Unidentified book",reasons={},seen={}}
        local item=held[book]
        if not item.seen[reason] then item.seen[reason]=true;item.reasons[#item.reasons+1]=reason end
    end
    for book,err in pairs(self.state.errors) do hold(book,friendlyIssue(err)) end
    for book in pairs(self.state.creates) do hold(book,friendlyIssue("Uncertain book creation")) end
    for _,manifest in ipairs(self.state.manifests) do
        for _,part in ipairs(manifest.parts) do
            if not part.id and self:included(part.book,part.start) then
                pending=pending+1
                if part.error or part.uncertain then hold(part.book,friendlyIssue(part.error or "outcome is uncertain"))
                elseif self.check_complete and not held[part.book] then hold(part.book,"Reading is still waiting. Use Retry failed items.") end
            end
        end
    end
    for _,event in ipairs(self.state.completions) do
        if not event.done and self:completionIncluded(event) then
            completions=completions+1
            if event.wait_for_close then hold(event.book,"Close this book to send its finished date.")
            elseif self.check_complete then hold(event.book,"Its finished date is waiting for earlier reading to sync.") end
        end
    end
    local items={}
    for key,item in pairs(held) do item.key=key;table.sort(item.reasons);items[#items+1]=item end
    table.sort(items,function(a,b) if a.title==b.title then return a.key<b.key end;return a.title<b.title end)
    local excluded=0
    if next(self.state.excluded) then
        local books=self.source:listBooks()
        if books then
            local seen={}
            for _,book in ipairs(books) do
                if self.state.excluded[book.book] and not seen[book.book] then
                    excluded=excluded+1;seen[book.book]=true
                end
            end
        else excluded=nil end
    end
    local status={held=items,excluded=excluded}
    local active=context.running or context.scheduled
    local clean=self.check_complete and #items==0 and pending==0 and completions==0 and not active
    local err=context.error or self.last_error
    if context.statistics_enabled==false then
        status.heading,status.message="Needs attention","Enable KOReader's Reading statistics plugin and recording, then choose Sync now."
    elseif self.state.auth_error then
        status.heading,status.message="Needs attention","Check or replace your Readwise access token, then retry."
    elseif context.online==false and not clean and (self.state.enabled or active or context.error) then
        status.heading,status.message="Needs attention","Waiting for Wi-Fi. No upload is running. Connect Wi-Fi and keep KOReader open to sync."
    elseif err then
        local phase=context.running and "The check is still in progress. "
            or (self.check_complete and "Finished checking. " or "The check couldn't finish. ")
        status.heading,status.message="Needs attention",phase..friendlyIssue(err)
        if context.scheduled then status.message=status.message.." Another check is scheduled automatically." end
    elseif active then
        status.heading,status.message="Working","Checking your reading and sending it to Readwise. Keep KOReader open and online."
        if #items>0 then status.message=status.message.." The books below are on hold; other reading can continue." end
    elseif clean then
        status.heading,status.message="Caught up","Done — nothing is uploading. All included reading and finished-book updates are synced. Nothing is on hold."
        if self.checked_at then status.message=status.message.."\nLast checked at "..os.date("%H:%M",self.checked_at).."." end
    elseif self.check_complete then
        status.heading,status.message="Needs attention","Finished checking. No uploads are running. The books below are still on hold; everything else has synced."
    elseif #items>0 then
        status.heading,status.message="Needs attention","No uploads are running. Some books are on hold. Choose Sync now to check the rest."
    else
        status.heading,status.message="Idle","No uploads are running. Reading is waiting to be checked. Choose Sync now."
    end
    if not active and not status.message:find("No uploads are running",1,true) and not status.message:find("nothing is uploading",1,true) then
        status.message=status.message.."\nNo uploads are running."
    end
    status.message=status.message..(self.state.enabled and "\nAutomatic uploads are on." or "\nAutomatic uploads are off.")
    if excluded==nil then status.message=status.message.."\nExclusion count unavailable. Reading statistics could not be read."
    elseif excluded>0 then status.message=status.message.."\n"..excluded..(excluded==1 and " book excluded." or " books excluded.") end
    status.message=status.message.."\nSync history: "..self:historyLabel().."."
    return status
end
function Sync:call(method,path,body)
    if method~="GET" then self:save() end
    self.did_request=true
    local result,err,status,retry = self.request(method,path,body)
    self.delay = method=="GET" and 3.1 or 1.3
    if not result then
        self.last_error = err or "Readwise request failed."
        if status==401 or status==403 then self.state.auth_error=true;self:save() end
        self.delay = math.max(30, retry or 0)
    end
    return result,err,status
end
function Sync:choose(key,id)
    assert(self.by_id[id] and self.by_id[id].status~="deleted", "Choose an existing non-deleted book")
    self.state.maps[key]=id
    self.state.creates[key]=nil
    self:save()
end
function Sync:setExcluded(key,exclude)
    self.state.excluded[key]=exclude and true or nil
    self.clean_scan=nil
    self.state.errors[key],self.held[key],self.choices[key]=nil,nil,nil
    self:rescan()
    self:save()
end
function Sync:reading(key,time)
    if self.check_complete and self:included(key,time) then self:rescan() end
    if self:included(key,time) then self.in_range[key]=true end
    local reads=self.state.readthroughs[key] or {}
    if #reads==0 then
        local read={start=time}
        for _,event in ipairs(self.state.completions) do
            if event.book==key and event.time>=time and (not read.completed or event.time<read.completed) then read.completed=event.time end
        end
        reads[1]=read;self.state.readthroughs[key]=reads;self:save()
    end
end
function Sync:reread(key,time)
    local reads=self.state.readthroughs[key] or {}
    reads[#reads+1]={start=time,explicit=true}
    self.state.readthroughs[key]=reads
    self:save()
end
function Sync:complete(key,time,wait_for_close)
    local events=self.state.completions
    for i=#events,1,-1 do
        if events[i].book==key then
            local reads=self.state.readthroughs[key] or {}
            local last=reads[#reads]
            if not last or (last.completed and last.completed==events[i].time) then return end
            break
        end
    end
    events[#events+1]={book=key,time=time,wait_for_close=wait_for_close or nil}
    if self:included(key,time) then self.check_complete=false end
    local reads=self.state.readthroughs[key] or {}
    if reads[#reads] then reads[#reads].completed=time end
    self:save()
end

function Sync:link(key,meta)
    if self.state.excluded[key] then return false end
    if self.state.book_keys[meta.md5]==false then
        self.state.errors[key]="Conflicting saved book identities need review.";return false
    end
    if self.state.maps[key] then return true end
    local exact,titles,isbns,likely={},{},{},{}
    for _,book in ipairs(self.books) do
        if type(book.id)=="number" then
            local product=value(book.product)
            if isbn(meta.isbn) and product and isbn(product.isbn)==isbn(meta.isbn) then isbns[#isbns+1]=book end
            if matches(meta,book) then exact[#exact+1]=book end
            if text(meta.title)~="" and text(meta.title)==text(book.title) then titles[#titles+1]=book end
            if book.status~="deleted" and likelyMatch(meta,book) then likely[#likely+1]=book end
        end
    end
    if #isbns>0 then exact=isbns end
    if #exact==1 and exact[1].status~="deleted" and (#isbns>0 or #likely<=1) then
        self.state.maps[key],self.state.creates[key]=exact[1].id,nil;self:save();return true
    end
    local candidates=#isbns>0 and isbns or (#likely>0 and likely or (#exact>0 and exact or titles))
    if #candidates>0 then
        self.choices[key]={title=meta.title,candidates=candidates}
        self.state.errors[key]="Choose the destination book in Resolve books."
        return false
    end
    if self.state.creates[key] then
        self.state.errors[key]="Uncertain book creation: no unique match yet; no automatic recreate."
        return false
    end
    if not isbn(meta.isbn) and (text(meta.title)=="" or text(meta.authors)=="" or text(meta.authors)=="n/a") then
        self.state.errors[key]="Missing native title/author; open the book or link it after fixing metadata."
        return false
    end
    self.state.creates[key]=true;self:save()
    local product={title=meta.title,author=meta.authors}
    if isbn(meta.isbn) then product={isbn=isbn(meta.isbn)} end
    local result,err,status=self:call("POST","/books",{items={ { product=product } }})
    local item=result and #result.results==1 and result.results[1]
    if item and type(item.book_id)=="number" and (item.status=="created" or item.status=="existing") then
        self.state.maps[key],self.state.creates[key]=item.book_id,nil
        -- Read the resulting library before deciding on shelves or dates.
        self.library_next,self.library_done="/books?limit=500",false
        self.books,self.by_id={},{}
    elseif (item and item.status=="error") or (status and status>=400 and status<500) then
        self.state.creates[key]=nil
        self.state.errors[key]=err or "Book creation was rejected; check native metadata."
        self.held[key]=true
    else
        self.state.errors[key]=err or "Uncertain book creation; waiting for a unique library match."
        self.held[key]=true
    end
    self:save()
    return nil -- A request was made; yield before the next one.
end

function Sync:sessionList(id)
    local cache=self.sessions[id]
    if not cache then cache={items={},next="/sessions?book_ids="..id.."&limit=1000"};self.sessions[id]=cache end
    if cache.done then return cache.items end
    local result,err=self:call("GET",cache.next)
    if not result then return nil,err end
    for _,item in ipairs(result.results) do cache.items[#cache.items+1]=item end
    cache.next=value(result.next)
    cache.done=not cache.next
    return nil -- One page per step, even on the last page.
end

local function sameSession(remote,payload)
    if remote.book_id~=payload.book_id or remote.started_at~=payload.started_at or remote.ended_at~=payload.ended_at
        or remote.format~="ebook" or remote.paused_seconds~=payload.paused_seconds then return false end
    for _,key in ipairs{"percent_at_start","percent_at_end"} do
        if type(remote[key])~="number" or math.abs(remote[key]-payload[key])>1e-8 then return false end
    end
    local device=value(remote.device) or {}
    for _,key in ipairs{"model","type","vendor"} do
        if value(device[key])~=(payload.device or {})[key] then return false end
    end
    return true
end
function Sync:finishRows(manifest)
    local changed=false
    for _,row in ipairs(manifest.rows) do
        local done=true
        for _,part in ipairs(manifest.parts) do
            for _,ref in ipairs(part.refs) do if ref.id==row.id and not part.id then done=false end end
        end
        if done and not self.state.acks[row.key] then
            self.state.acks[row.key]=true
            if row.source_key then self.state.ack_sources[row.source_key]=row.key end
            changed=true
        end
    end
    if changed then self:save() end
end
function Sync:markReadingSynced(part)
    local reads=self.state.readthroughs[part.book] or {}
    for n=#reads,1,-1 do
        local read=reads[n]
        if part.start>=read.start and (not read.completed or part.start<read.completed) then read.synced=true;return end
    end
end
function Sync:preparePart(manifest,part)
    if not self:included(part.book,part.start) then return end
    local refs={}
    for _,row in ipairs(manifest.rows) do
        for _,ref in ipairs(part.refs) do if ref.id==row.id then refs[#refs+1]=row;break end end
    end
    local rows,err=self.source:load(refs)
    if not rows then part.error=err;self.held[part]=true;self.state.errors[part.book]=err;return end
    local id=self.state.maps[part.book]
    local payload
    if not part.attribution_version then
        -- Older uncertain writes must reconcile using the metadata they originally sent.
        if part.uncertain then
            part.device={model="Palma 2",vendor="ONYX",type="Handset"}
            part.timezone="Europe/Berlin"
        else part.device=self.device end
        part.attribution_version=1
    end
    payload,err=H.payload(part,rows,id,part.timezone,part.device)
    if not payload then part.error=err;self.held[part]=true;self.state.errors[part.book]=err;return end
    if part.finish>os.time() then
        self.state.errors[part.book]="Native reading ends in the future; check the device clock. Source retained."
        self.held[part]=true;return
    end
    local feed_after=self.state.public_feed_after
    if type(feed_after)=="number" and feed_after>0 and part.start>feed_after
        and (part.publish_to_feed==true or (part.publish_to_feed==nil and not part.uncertain)) then
        payload.publish_to_feed=true
        for _,ref in ipairs(part.refs) do
            -- A split of an older native span is still historical reading.
            if rows[ref.id].start_time<=feed_after then payload.publish_to_feed=false;break end
        end
    end
    local sessions,lookup_error=self:sessionList(id)
    if not sessions then
        if lookup_error then self.held[part]=true;part.error=lookup_error;self.state.errors[part.book]=lookup_error end
        return
    end
    local exact,overlap={},false
    for _,remote in ipairs(sessions) do
        if not remote.is_deleted or remote.is_deleted==JSON.util.null then
            if sameSession(remote,payload) then exact[#exact+1]=remote end
            if type(remote.started_at)=="string" and type(remote.ended_at)=="string"
                and remote.started_at<payload.ended_at and remote.ended_at>payload.started_at then overlap=true end
        end
    end
    if #exact==1 and type(exact[1].id)=="number" then
        part.id,part.uncertain,part.error=exact[1].id,nil,nil
        self:markReadingSynced(part);self:save();self:finishRows(manifest);return
    end
    if #exact>1 or overlap or (part.uncertain and not self.retry_uncertain[part]) then
        part.error="Uncertain or overlapping session: retained for reconciliation; not resent."
        self.state.errors[part.book]=part.error;self.held[part]=true;self:save();return
    end
    local book=self.by_id[id]
    if not book or book.status=="deleted" then
        self.state.errors[part.book]="Destination book is missing or deleted; check the account and mapping."
        self.held[part]=true;return
    end
    local reads=self.state.readthroughs[part.book] or {}
    local read=reads[#reads]
    if read and not read.completed and part.start>=read.start and not part.reading_applied
        and (book.status~="currently_reading" or not value(book.started_reading_at)) then
        if self.state.auto_reading_status==false or (book.status=="finished" and not read.explicit) then
            return payload,sessions
        end
        local update={id=id,status="currently_reading"}
        if not value(book.started_reading_at) then update.started_reading_at=utc(read.start) end
        local result,update_error=self:call("PATCH","/books",{items={update}})
        if result and #result.results==1 and result.results[1].status=="updated" then
            part.reading_applied=true;book.status="currently_reading"
            book.started_reading_at=value(book.started_reading_at) or update.started_reading_at
            self:save()
        else self.state.errors[part.book]=update_error or "Reading shelf update was rejected.";self.held[part]=true end
        return
    end
    return payload,sessions
end

function Sync:part(manifest,part)
    local payload,sessions=self:preparePart(manifest,part)
    if not payload then return end
    local parts,items={part},{payload}
    local candidates,cutoff={},math.huge
    for _,other in ipairs(self.state.manifests) do
        for _,candidate in ipairs(other.parts) do
            if candidate.book==part.book and not candidate.id and candidate~=part and self:included(candidate.book,candidate.start) then
                if other==manifest then candidates[#candidates+1]=candidate
                else cutoff=math.min(cutoff,candidate.start) end
            end
        end
    end
    table.sort(candidates,function(a,b) return a.start<b.start end)
    for _,candidate in ipairs(candidates) do
        if #parts==10 or candidate.start>=cutoff or self.held[candidate] or candidate.start<parts[#parts].finish then break end
        local boundary=false
        for _,event in ipairs(self.state.completions) do
            if event.book==part.book and event.time>part.start and event.time<=candidate.start then boundary=true end
        end
        for _,read in ipairs(self.state.readthroughs[part.book] or {}) do
            if read.start>part.start and read.start<=candidate.start then boundary=true end
        end
        if boundary then break end
        local next_payload=self:preparePart(manifest,candidate)
        if self.did_request then return end
        if not next_payload then break end
        parts[#parts+1],items[#items+1]=candidate,next_payload
    end
    for index,pending in ipairs(parts) do
        self.retry_uncertain[pending]=nil
        pending.uncertain=true
        pending.publish_to_feed=items[index].publish_to_feed
    end
    -- Save the uncertainty and visibility of each attempt before starting HTTP.
    local result,create_error,status=self:call("POST","/sessions",{items=items})
    local aligned=result and #result.results==#parts
    for index,pending in ipairs(parts) do
        local item=aligned and result.results[index]
        if type(item)=="table" and type(item.session_id)=="number" and (item.status=="created" or item.status=="existing") then
            pending.id,pending.uncertain,pending.error=item.session_id,nil,nil
            self:markReadingSynced(pending)
            -- Ignore the position echoed by our own latest upload on wake.
            if self.state.pull_position and item.status=="created" then
                self.state.positions=self.state.positions or {}
                self.state.positions[pending.book]={id=items[index].book_id,seen=items[index].percent_at_end}
            end
            local remote={}
            for k,v in pairs(items[index]) do remote[k]=v end
            remote.id=item.session_id;sessions[#sessions+1]=remote
        else
            if (type(item)=="table" and item.status=="error") or (status and status>=400 and status<500) then pending.uncertain=nil end
            pending.error=create_error or "Session creation was rejected or its outcome is uncertain."
            self.state.errors[pending.book]=pending.error;self.held[pending]=true
        end
    end
    self:save()
    self:finishRows(manifest)
end

function Sync:completion(event)
    if not self:completionIncluded(event) then return end
    local reads=self.state.readthroughs[event.book] or {}
    local latest=reads[#reads]
    local superseded=latest and latest.synced and latest.start>event.time
    for _,later in ipairs(self.state.completions) do
        if later.book==event.book and later.done and later.time>event.time then superseded=true end
    end
    if superseded then event.done=true;self:save();return end
    if self.held[event.book] or self.state.errors[event.book] then return end
    local id=self.state.maps[event.book]
    if not id then
        self.held[event.book]=true;self.state.errors[event.book]="Completion needs a linked book and native metadata.";return
    end
    if latest and latest.start>event.time then
        local remote,err=self:sessionList(id)
        if not remote then
            if err then self.state.errors[event.book]=err;self.held[event.book]=true end
            return
        end
        for _,session in ipairs(remote) do
            if session.book_id==id and (not session.is_deleted or session.is_deleted==JSON.util.null)
                and type(session.started_at)=="string" and session.started_at>=utc(latest.start) then
                event.done=true;self:save();return
            end
        end
    end
    local update={id=id,status="finished",finished_reading_at=utc(event.time)}
    local result,err=self:call("PATCH","/books",{items={update}})
    if result and #result.results==1 and result.results[1].status=="updated" then
        event.done=true
        if self.by_id[id] then self.by_id[id].status="finished" end
        self:save()
    else self.state.errors[event.book]=err or "Completion update was rejected.";self.held[event.book]=true end
end

function Sync:fetchLibraryPage()
    local result=self:call("GET",self.library_next)
    if not result then return false end
    for _,book in ipairs(result.results) do
        self.books[#self.books+1]=book;self.by_id[book.id]=book
    end
    self.library_next=value(result.next)
    self.library_done=not self.library_next
    return true
end

function Sync:step(manual)
    self.delay=.1
    self.did_request=false
    if (not self.state.enabled and not manual) or self.state.auth_error then return false end
    local blocked,earliest={},{}
    for _,manifest in ipairs(self.state.manifests) do
        for _,part in ipairs(manifest.parts) do
            if not part.id and self:included(part.book,part.start) and (not earliest[part.book] or part.start<earliest[part.book].start) then earliest[part.book]=part end
        end
    end
    for book,part in pairs(earliest) do if self.held[part] then blocked[book]=true end end
    for index,manifest in ipairs(self.state.manifests) do
        local all=true
        for _,part in ipairs(manifest.parts) do
            if not part.id then
                all=false
                if earliest[part.book]==part and not self.held[part] and not blocked[part.book] then
                    local waiting=false
                    for _,event in ipairs(self.state.completions) do
                        if self:completionIncluded(event) and not event.done and not event.wait_for_close and event.book==part.book and event.time<=part.start
                            and not self.state.errors[event.book] and not self.held[event.book] then
                            -- A close-flushed row may be behind the old cursor, even when manifests already exist.
                            if self.pending or (not self.scan_done and (not self.cursor or self.cursor.time<event.time)) then
                                waiting=true;break
                            end
                            if not self.library_done then return self:fetchLibraryPage() end
                            self:completion(event);return true
                        end
                    end
                    if not waiting then
                        if not self.library_done then return self:fetchLibraryPage() end
                        self:part(manifest,part);return true
                    end
                end
            end
        end
        if all then
            self:finishRows(manifest)
            table.remove(self.state.manifests,index);self:save();return true
        end
    end
    if not self.pending and not self.scan_done and not self.cursor and self.source.revision then
        self.scan_revision=self.source:revision()
        if self.clean_scan and self.scan_revision==self.clean_scan.revision then
            self.scan_done=true
            for book in pairs(self.clean_scan.in_range) do self.in_range[book]=true end
        end
    end
    if not self.pending and not self.scan_done then
        local rows,err,cursor,done=self.source:scan(self.cursor)
        if not rows then self.last_error=err;return false end
        self.pending,self.cursor,self.scan_done=rows,cursor,done
    end
    if self.pending then
        local rows=self.pending
        local needs_plan=false
        for _,row in ipairs(rows) do
            self.state.meta[row.book]=self.state.meta[row.book] or {title=row.title,authors=row.authors,md5=row.md5}
            if self:included(row.book,row.start_time) then
                self.in_range[row.book]=true
                local previous=row.source_key and self.state.ack_sources[row.source_key]
                if not self.state.acks[row.key] or row.identity_error or (previous and previous~=row.key) then
                    needs_plan=true
                end
            end
        end
        if not needs_plan then self.pending=nil;return true end
        local covered=H.covered(rows,self.state.excluded,self.state.history_start)
        for _,row in ipairs(rows) do
            local included=self:included(row.book,row.start_time)
            if included and row.identity_error then row.context=true;self.state.errors[row.book]=row.identity_error end
            if included and row.source_key and self.state.ack_sources[row.source_key] and self.state.ack_sources[row.source_key]~=row.key then
                local container=covered[row.key]
                if not (container and self.state.acks[container.key] and self.state.ack_sources[row.source_key]==container.key) then
                    row.context=true
                    self.state.errors[row.book]="Already uploaded native row changed; not exporting it again automatically."
                end
            end
            if included and not row.context and not self.state.acks[row.key] and not self.held[row.book] then
                if not self.state.maps[row.book] and not self.library_done then return self:fetchLibraryPage() end
                local linked=self:link(row.book,self.state.meta[row.book])
                if linked==nil then return true end
                if not linked then self.held[row.book]=true end
            end
        end
        for _,row in ipairs(rows) do if self.held[row.book] or blocked[row.book] then row.context=true end end
        local used,boundaries=self:planningInputs()
        local manifest,errors=H.plan(rows,used,self.gap or 30,boundaries,self.state.excluded,self.state.history_start)
        for _,row in ipairs(rows) do if errors[row.key] then self.state.errors[row.book]=errors[row.key] end end
        if #manifest.parts>0 then
            self.state.manifests[#self.state.manifests+1]=manifest
            self:save()
        end
        self.pending=nil;return true
    end
    for _,event in ipairs(self.state.completions) do
        if self:completionIncluded(event) and not event.done and not event.wait_for_close and not blocked[event.book] and not self.held[event.book] and not self.state.errors[event.book] then
            if not self.library_done then return self:fetchLibraryPage() end
            if not self.state.maps[event.book] then
                local linked=self:link(event.book,self.state.meta[event.book] or {})
                if linked==nil then return true end
                if not linked then self.held[event.book]=true;return true end
            end
            self:completion(event);return true
        end
    end
    if self.scan_revision and not next(self.state.errors) and not next(self.state.creates)
        and #self.state.manifests==0 and self.source:revision()==self.scan_revision then
        self.clean_scan={revision=self.scan_revision,in_range=self.in_range}
    end
    self.check_complete,self.checked_at=true,os.time()
    return false
end

Sync.normalizeISBN=isbn
return Sync
