local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("readwisebooks_settings")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local util = require("util")
local Version = require("version")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")
local shared = {}
local SETTINGS_FILE = DataStorage:getSettingsDir() .. "/readwisebooks.lua"
local HISTORY_OPTIONS={
    {mode="future",text="Future only (from now)"},
    {mode="30days",text="Last 30 days"},
    {mode="365days",text="Last 365 days"},
    {mode="all",text="Entire history"},
}
local function resumeRequest(thread,...)
    local ok=coroutine.resume(thread,...)
    if not ok then
        shared.step_active,shared.running=false,false
        shared.owner.sync_error="Sync stopped to preserve pending work. Check settings storage and plugin compatibility."
    end
end

local ReadwiseBooks = WidgetContainer:extend{ name = "readwisebooks", is_doc_only = false }

function ReadwiseBooks:init()
    if shared.owner then shared.owner:cancelPosition() end
    local fresh=not shared.settings
    shared.settings = shared.settings or LuaSettings:open(SETTINGS_FILE)
    shared.state = shared.state or shared.settings:readSetting("sync") or { enabled=false }
    self.settings,self.state,shared.owner=shared.settings,shared.state,self
    if fresh then
        if self.state.public_feed_after then
            -- A recovered backup may predate the user's decision to turn posting off.
            local ok,primary=pcall(LuaSettings.readPrimary,LuaSettings,SETTINGS_FILE)
            if not ok or type(primary.sync)~="table" or primary.sync.public_feed_after~=self.state.public_feed_after then
                self.state.public_feed_after=nil
            end
        end
        -- A crashed process cannot flush its old active page; native persistence defines recovery.
        for _,event in ipairs(self.state.completions or {}) do event.wait_for_close=nil end
    end
    if not shared.tick then shared.tick=function()
        shared.scheduled=false
        if shared.owner then shared.owner:drainStep() end
    end end
    if not shared.page_task then shared.page_task=function() if shared.owner then shared.owner:startSync(false) end end end
    if not shared.status_hook then
        local BookList=require("ui/widget/booklist")
        local original=BookList.setBookInfoCacheProperty
        -- Stable KOReader has no status-change event; all native status controls use this cache setter.
        BookList.setBookInfoCacheProperty=function(file,property,value)
            original(file,property,value)
            if property=="status" and shared.owner then
                local ok=pcall(shared.owner.captureStatus,shared.owner,file,value)
                if not ok then shared.owner.sync_error="Could not persist book status. Check writable settings storage." end
            end
        end
        shared.status_hook=true
    end
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    if self.state.enabled then self:scheduleSync(.5) end
end

function ReadwiseBooks:onDispatcherRegisterActions()
    Dispatcher:registerAction("readwisebooks_sync", {
        category="none",event="SyncReadwiseBooks",title=_("Readwise Books: Sync now"),general=true,
    })
end

function ReadwiseBooks:onSyncReadwiseBooks()
    self:startSync(true)
    return true
end

function ReadwiseBooks:addToMainMenu(menu)
    menu.readwisebooks = {
        text = _("Readwise Books"),
        id = "readwisebooks",
        new = true, -- Keep the original placement without KOReader's NEW prefix.
        sub_item_table = {
            { text=_("Check Readwise reading position"),checked_func=function() return self.state.pull_position==true end,
                help_text=_("When online, check the linked book on open, wake, reconnect and Sync now. Ask before jumping. Works with Automatic uploads off."),
                callback=function() self:togglePosition() end },
            { text=_("Automatic uploads"),checked_func=function() return self.state.enabled end,
                callback=function() self:toggleSync() end },
            { text=_("Post future sessions to public feed"),
                checked_func=function() return self.state.public_feed_after~=nil end,
                help_text=_("Publish new reading on your public Readwise Books feed. Only sessions that start after you turn this on can be public. Historical reading and retries of private uploads stay private."),
                callback=function() self:togglePublicFeed() end },
            { text=_("Mark new books as reading"),checked_func=function() return self.state.auto_reading_status~=false end,
                help_text=_("On upload, move newly read books to Readwise's Currently reading shelf. Opening a book alone does not change its shelf. Finished status has its own setting."),
                callback=function() self:toggleReadingStatus() end },
            { text=_("Mark books as finished"),checked_func=function() return self.state.auto_finished_status~=false end,
                help_text=_("On sync, send books you mark finished in KOReader to Readwise's Finished shelf, using the saved date. Off keeps dates locally. Re-enabling syncs saved dates."),
                callback=function() self:toggleFinishedStatus() end },
            { text_func=function() return (shared.running or shared.waiting_online) and _("Stop current sync") or _("Sync now") end,
                callback=function() if shared.running or shared.waiting_online then self:stopSync();self:message("Stopped. No uploads are running. Pending reading is kept.") else self:onSyncReadwiseBooks() end end },
            { text=_("Sync status"),callback=function() self:showQueue() end },
            { text=_("Upload current EPUB"),
                text_func=function() return (shared.epub or shared.epub_waiting) and _("Stop EPUB upload") or _("Upload current EPUB") end,
                enabled_func=function() return shared.epub~=nil or shared.epub_waiting~=nil or (self.ui.document~=nil and not self.closed) end,
                callback=function()
                    if shared.epub or shared.epub_waiting then self:stopEpubUpload();self:message("EPUB upload stopped. Choose Upload current EPUB again to check saved work.")
                    else self:uploadCurrentEpub() end
                end },
            { text=_("Sync history"),callback=function() self:showHistoryChoices() end },
            { text=_("Retry failed items"),callback=function() self:retryFailedItems() end },
            { text=_("Resolve books"),sub_item_table_func=function() return self:bookChoices() end },
            { text=_("Exclude books"),sub_item_table_func=function() return self:bookExclusions() end },
            { text=_("Start reread"),enabled_func=function() return self.book_key~=nil end,
                callback=function()
                    self:ensureEngine():reread(self.book_key,os.time());self:message("Reread boundary saved. The shelf changes after new recorded reading.")
                end },
            { text=_("Upload after page changes"),callback=function() self:editPageThreshold() end },
            { text = _("Access token"), callback = function() self:editToken() end },
            { text = _("Test connection (read only)"), callback = function() self:testConnection() end },
            { text = _("Connection status"), callback = function()
                UIManager:show(InfoMessage:new{ text = self.last_report or _("Connection has not been tested in this KOReader session.") })
            end },
            { text = _("About this build"), callback = function()
                UIManager:show(InfoMessage:new{ text = string.format(_("Readwise Books %s\n\nUpload reading statistics and completion. Optionally check the open book’s position on Readwise. Sync now uploads non-excluded books within your chosen history range, even with Automatic uploads off. Finished dates stay saved locally. Reconstructed fractions are estimates.\n\nSessions use the detected device model and your Readwise profile timezone. Check your device clock and profile timezone before importing history. Public feed posting is off by default."), self.version) })
            end },
        },
    }
end

function ReadwiseBooks:stopEpubUpload()
    shared.epub_waiting=nil
    local run=shared.epub
    if not run then return end
    shared.epub=nil
    if run.pending then UIManager:unschedule(run.pending) end
    if run.progress then UIManager:close(run.progress) end
    if run.inflight and shared.worker then shared.worker:cancel() end
    self:scheduleSync(.5)
end

function ReadwiseBooks:epubRequest(run,task,deadline,delay)
    local thread=assert(coroutine.running())
    run.pending=function()
        run.pending=nil
        if shared.epub~=run then return end
        run.inflight=true
        shared.owner:ensureWorker():run(task,function(...)
            run.inflight=false
            if shared.epub~=run then return end
            local ok=coroutine.resume(thread,...)
            if not ok then
                shared.owner:stopEpubUpload()
                shared.owner:message("EPUB upload stopped. Could not save or check upload state. Saved work is kept; check settings storage before retrying.")
            end
        end,deadline)
    end
    UIManager:scheduleIn(delay or .01,run.pending)
    return coroutine.yield()
end

function ReadwiseBooks:uploadCurrentEpub(restart,expected_path,edition_confirmation)
    if self.suspending or shared.stopping or shared.epub or shared.epub_waiting then return end
    local path=self.ui.document and not self.closed and self.ui.document.file
    if not path or not path:lower():match("%.epub$") then self:message("Open an EPUB file before uploading. Other formats are unsupported.");return end
    if expected_path and path~=expected_path then self:message("The open book changed. Choose Upload current EPUB again.");return end
    local token=self.settings:readSetting("token")
    if not token or token=="" then self:message("Enter your Readwise access token first.");return end
    if shared.running or shared.waiting_online or shared.testing or (shared.worker and shared.worker.busy) then
        self:message("A sync or connection request is running. Stop it or try the EPUB upload again shortly.");return
    end
    local props=self.ui.doc_settings and self.ui.doc_settings:readSetting("doc_props") or {}
    local run={path=path,book_key=self.book_key,props={isbn=props.isbn,identifiers=props.identifiers}}
    shared.epub_waiting=run
    NetworkMgr:runWhenOnline(function()
        local owner=shared.owner
        if shared.epub_waiting~=run then return end
        shared.epub_waiting=nil
        if shared.running or shared.waiting_online or shared.testing or (shared.worker and shared.worker.busy) then
            owner:message("A sync or connection request is running. Try the EPUB upload again shortly.");return
        end
        if owner.suspending or not owner.ui.document or owner.ui.document.file~=path or owner.closed then
            owner:stopEpubUpload();owner:message("The open book changed. Choose Upload current EPUB again.");return
        end
        shared.epub=run
        run.progress=InfoMessage:new{text="Uploading EPUB to Readwise Books. Keep KOReader awake. Use Stop EPUB upload in the menu to interrupt; saved work is kept."}
        UIManager:show(run.progress)
        local thread=coroutine.create(function()
            local Upload=require("readwisebooks_upload")
            local engine=Upload.new(shared.state,function(method,route,body)
                return shared.owner:epubRequest(run,function()
                    return require("readwisebooks_http").request(token,method,route,body)
                end,20,3.1)
            end,function(file,record)
                return shared.owner:epubRequest(run,function()
                    return require("readwisebooks_http").putFile(file,record)
                end,610)
            end,function() shared.owner:persistSync() end,function(file)
                return shared.owner:epubRequest(run,function() return Upload.inspect(file) end,610)
            end)
            local message,err,can_restart,approval=engine:run(path,run.book_key,restart,run.props,edition_confirmation)
            if shared.epub~=run then return end
            local current=shared.owner
            current:stopEpubUpload()
            if approval then
                UIManager:show(require("ui/widget/confirmbox"):new{
                    text=err,
                    ok_text="Upload anyway",
                    ok_callback=function() shared.owner:uploadCurrentEpub(restart,path,approval) end,
                })
            elseif can_restart then
                UIManager:show(require("ui/widget/confirmbox"):new{
                    text=err.." Start a fresh upload? The saved status will be checked again first.",
                    ok_text="Start fresh upload",
                    ok_callback=function() shared.owner:uploadCurrentEpub(true,path) end,
                })
            else current:message(message or (err or "EPUB upload could not be confirmed. Saved work is kept.")) end
        end)
        local ok=coroutine.resume(thread)
        if not ok then owner:stopEpubUpload();owner:message("EPUB upload could not start. Check settings storage and plugin compatibility.") end
    end)
end

function ReadwiseBooks:editToken()
    local dialog
    dialog = InputDialog:new{
        title = _("Readwise access token"),
        input = self.settings:readSetting("token") or "",
        text_type = "password",
        description = _("Use your personal token from readwise.io/access_token. Stored in settings/readwisebooks.lua.\n\nReplacing the token assumes the same account. Account switching is unsupported; future pending uploads would use the new credentials. Leave empty to remove the token."),
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local token = dialog:getInputText():match("^%s*(.-)%s*$")
                if token:find("[%s%c]") then
                    UIManager:show(InfoMessage:new{ text = _("Token cannot contain spaces or control characters.") })
                    return
                end
                local previous,auth_error=self.settings:readSetting("token"),self.state.auth_error
                self.settings:saveSetting("token", token)
                self.state.auth_error=nil
                local ok=pcall(self.persistSync,self)
                if not ok then
                    self.settings:saveSetting("token",previous);self.state.auth_error=auth_error
                    self:message("Could not save the access token. Check settings storage and retry.");return
                end
                self:stopEpubUpload()
                self:cancelPosition()
                if shared.worker then shared.worker:cancel() end
                if self.state.enabled then self:scheduleSync(.5) end
                self.last_report = nil
                UIManager:close(dialog)
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ReadwiseBooks:testConnection()
    local token = self.settings:readSetting("token")
    if not token or token == "" then
        UIManager:show(InfoMessage:new{ text = _("Enter your Readwise access token first.") })
        return
    end
    if shared.testing or shared.epub then return end
    if shared.worker and shared.worker.busy then self:message("A sync request is running. Try the connection test again shortly.");return end
    NetworkMgr:runWhenOnline(function()
        if shared.testing or shared.epub then return end
        if shared.worker and shared.worker.busy then return end
        shared.testing = true
        local progress = InfoMessage:new{ text = _("Testing Readwise Books connection…\n\nThis reads library metadata only. The request runs in the background.") }
        UIManager:show(progress)
        UIManager:nextTick(function()
            if shared.owner.suspending then shared.testing=false;UIManager:close(progress);return end
            self:ensureWorker():run(function()
                return require("readwisebooks_http").probe(token)
            end,function(result,err)
                shared.testing = false
                UIManager:close(progress)
                local report
                if not result then
                    report = _("Connection test failed: ") .. err
                else
                    report = _("Connection test successful.\nAuthentication and Readwise Books library access passed.")
                end
                self.last_report = report .. "\nKOReader: " .. Version:getShortVersion()
                    .. string.format(_("\nPlugin: %s"), self.version)
                UIManager:show(InfoMessage:new{ text = self.last_report })
            end)
        end)
    end)
end

function ReadwiseBooks:message(text)
    UIManager:show(InfoMessage:new{text=text})
end

function ReadwiseBooks:persistSync(only_if_changed)
    if only_if_changed then
        local ok, saved = pcall(LuaSettings.readPrimary, LuaSettings, SETTINGS_FILE)
        if ok and util.tableEquals(saved.sync, self.state) then return end
    end
    self.state.revision=(self.state.revision or 0)+1
    self.settings:saveSetting("sync",self.state)
    self.settings:flush()
    -- The write barrier must verify the primary, never a fallback backup.
    local check=LuaSettings:readPrimary(SETTINGS_FILE).sync or {}
    assert(check.revision==self.state.revision,"Readwise sync bookkeeping could not be saved")
end

function ReadwiseBooks:ensureWorker()
    shared.worker=shared.worker or require("readwisebooks_worker").new()
    return shared.worker
end

function ReadwiseBooks:backgroundRequest(method,path,body)
    local thread=assert(coroutine.running(),"Readwise requests must run in a sync coroutine")
    local token=shared.settings:readSetting("token")
    self:ensureWorker():run(function()
        return require("readwisebooks_http").request(token,method,path,body)
    end,function(...) resumeRequest(thread,...) end)
    return coroutine.yield()
end

function ReadwiseBooks:ensureEngine()
    if not shared.engine then
        local Source=require("readwisebooks_source")
        shared.engine=require("readwisebooks_sync").new(self.state,
            Source.new(DataStorage:getSettingsDir() .. "/statistics.sqlite3"),
            function(method,path,body)
                return shared.owner:backgroundRequest(method,path,body)
            end,
            function() shared.owner:persistSync() end,require("device").model)
    end
    local stats=self.ui.statistics
    local options=stats and stats.settings or (G_reader_settings and G_reader_settings:readSetting("statistics",{})) or {}
    shared.engine.gap=math.max(30,options.min_sec or 0)
    return shared.engine
end

function ReadwiseBooks:statisticsEnabled()
    local disabled=G_reader_settings and G_reader_settings:readSetting("plugins_disabled",{}) or {}
    local options=self.ui.statistics and self.ui.statistics.settings
        or (G_reader_settings and G_reader_settings:readSetting("statistics",{})) or {}
    return not disabled.statistics and options.is_enabled~=false
end

function ReadwiseBooks:flushStatistics(only_if_reading)
    local stats=not self.closed and self.ui.statistics
    if not stats or not stats.settings.is_enabled then return end
    if only_if_reading and stats.page_stat then
        -- Native insertDB ignores zero-duration entries but still updates the database.
        for _,entries in pairs(stats.page_stat) do
            for _,entry in ipairs(entries) do
                if entry[2]>0 then stats:insertDB();return end
            end
        end
        return
    end
    stats:insertDB()
end

function ReadwiseBooks:toggleSync()
    local token=self.settings:readSetting("token")
    if not self.state.enabled and (not token or token=="") then self:message("Enter a Readwise token first.");return end
    self:ensureEngine()
    if not self.state.enabled and not self:ensureHistoryChoice(function(owner) owner:toggleSync() end) then return end
    self.state.enabled=not self.state.enabled
    if self.state.enabled then shared.engine:rescan() end
    self:persistSync()
    if self.state.enabled then self:scheduleSync(.5)
    else self:stopSync() end
end

function ReadwiseBooks:togglePublicFeed()
    local enabling=self.state.public_feed_after==nil
    self.state.public_feed_after=enabling and os.time() or nil
    local ok=pcall(self.persistSync,self)
    if not ok then
        self.state.public_feed_after=nil
        local saved_off=pcall(self.persistSync,self)
        if saved_off then
            self:message(_("Public feed posting is off. Could not save the requested change."))
        else
            self:message(_("Public feed posting is off for this run. Check settings storage before restarting KOReader."))
        end
    end
end

function ReadwiseBooks:toggleReadingStatus()
    self:stopSync()
    self.state.auto_reading_status=self.state.auto_reading_status==false
    self:persistSync()
    self:message(self.state.auto_reading_status
        and "Newly read books will move to Currently reading on their next reading upload, including Sync now."
        or "Starting a book will not change its shelf. Reading sessions still sync; finished status follows its own setting.")
    if self.state.enabled then self:scheduleSync(.5) end
end

function ReadwiseBooks:toggleFinishedStatus()
    self:stopSync()
    self.state.auto_finished_status=self.state.auto_finished_status==false
    self:ensureEngine():rescan()
    self:persistSync()
    self:message(self.state.auto_finished_status
        and "Finished books will move to Readwise's Finished shelf with their saved dates on the next sync, including Sync now."
        or "Finished dates stay on this device without changing Readwise's shelf. Reading sessions still sync.")
    if self.state.enabled then self:scheduleSync(.5) end
end

-- Position checks share the upload worker. Keep the next upload queued until
-- the reader has chosen, so a session cannot replace the position being offered.
local function currentPosition(ui)
    local reader=ui.paging or ui.rolling
    if not reader or not reader.getLastPercent then return end
    local percent=reader:getLastPercent()
    if type(percent)=="number" and percent>=0 and percent<=1 then return percent end
end

function ReadwiseBooks:cancelPosition()
    local check=self.position_check
    self.position_check=nil
    if check and check.dialog then UIManager:close(check.dialog) end
end

function ReadwiseBooks:queuePosition()
    local key=self.book_key
    if not self.state.pull_position or not key or self.closed or self.suspending or self.position_check
        or self.state.auth_error or self.state.excluded[key] or shared.epub then return end
    local id=self.state.maps[key]
    local token=self.settings:readSetting("token")
    if type(id)~="number" or id<=0 or id%1~=0 or not token or token=="" then return end
    local here=currentPosition(self.ui)
    if here then self.position_check={key=key,id=id,here=here} end
end

function ReadwiseBooks:positionStillValid(check)
    return self.position_check==check and shared.owner==self and not self.closed and not self.suspending
        and self.state.pull_position and self.book_key==check.key and self.state.maps[check.key]==check.id
        and not self.state.excluded[check.key] and currentPosition(self.ui)==check.here
end

function ReadwiseBooks:finishPosition(check,go)
    if self.position_check~=check then return end
    local valid=self:positionStillValid(check)
    self.position_check=nil
    if valid and check.remote then
        local state,key=self.state,check.key
        state.positions=state.positions or {}
        local previous=state.positions[key]
        state.positions[key]={id=check.id,seen=check.remote}
        if go then
            -- Save before navigating. Native statistics finalize the previous
            -- page and start the destination page in the same second.
            state.jumps=state.jumps or {}
            local cuts=state.jumps[key] or {}
            state.jumps[key]=cuts
            cuts[#cuts+1]=os.time()
        end
        if not pcall(self.persistSync,self) then
            state.positions[key]=previous
            if go then table.remove(state.jumps[key]) end
            self:message(_("Could not save the Readwise position. Stayed here. Check settings storage."))
        elseif go then
            local Event=require("ui/event")
            if check.page then
                self.ui:handleEvent(Event:new("GotoPage",check.page))
            else
                self.ui:handleEvent(Event:new("GotoPercent",check.remote*100))
            end
            -- A slow settings flush can cross a second. Use the actual
            -- destination tuple so the tail of the old page cannot merge.
            local stats=self.ui.statistics
            local entries=stats and stats.page_stat and stats.page_stat[stats.curr_page]
            local tuple=entries and entries[#entries]
            local cuts=state.jumps[key]
            if tuple and tuple[1]>cuts[#cuts] then
                cuts[#cuts]=tuple[1]
                if not pcall(self.persistSync,self) then
                    self:message(_("Could not save the exact jump time. Check settings storage."))
                end
            end
        end
    end
    self:scheduleSync(.1)
end

function ReadwiseBooks:offerPosition(check,book)
    local remote=type(book)=="table" and book.progress
    if not self:positionStillValid(check) or not remote or book.id~=check.id or book.status=="deleted"
        or type(remote)~="number" or not (remote>=0 and remote<=1) then
        return self:finishPosition(check)
    end
    local previous=self.state.positions and self.state.positions[check.key]
    if previous and type(previous.seen)=="number" and previous.id==check.id and math.abs(previous.seen-remote)<.005 then
        return self:finishPosition(check)
    end
    check.remote=remote
    if remote<=.01 or remote>=.99 or math.abs(remote-check.here)<.02 then
        return self:finishPosition(check)
    end
    local ui=self.ui
    local pages=ui.paging and ui.paging.number_of_pages
    if ui.rolling and ui.view and ui.view.view_mode=="page" then pages=ui.document.info.number_of_pages end
    if pages and pages>0 then
        -- Positions are page ends. Allow for rounding to four decimal places.
        check.page=math.max(1,math.min(pages,math.ceil(remote*pages-pages*.00005)))
        if check.page==(ui.paging or ui.rolling).current_page then return self:finishPosition(check) end
    end
    check.dialog=require("ui/widget/confirmbox"):new{
        text=string.format(_("Readwise Books is at %.1f%%. You’re at %.1f%% here.\n\nGo to the Readwise position?"),remote*100,check.here*100),
        ok_text=_("Go"),cancel_text=_("Stay here"),
        ok_callback=function() self:finishPosition(check,true) end,
        cancel_callback=function() self:finishPosition(check,false) end,
    }
    UIManager:show(check.dialog)
end

function ReadwiseBooks:checkPosition()
    local check=self.position_check
    if not self:positionStillValid(check) or not NetworkMgr:isOnline() then return self:finishPosition(check) end
    local token=self.settings:readSetting("token")
    self:ensureWorker():run(function()
        return require("readwisebooks_http").request(token,"GET","/books?ids="..check.id)
    end,function(result,err,status,retry)
        if self.position_check~=check then return end
        shared.next_request=os.time()+(result and 3.1 or math.max(30,retry or 0))
        if err then self.sync_error=err end
        self:offerPosition(check,result and result.results and result.results[1])
    end)
end

function ReadwiseBooks:togglePosition()
    self.state.pull_position=not self.state.pull_position
    if not pcall(self.persistSync,self) then
        self.state.pull_position=false
        self:message(_("Position checks are off. Could not save settings."))
    end
    if self.state.pull_position then self:queuePosition() else self:cancelPosition() end
    self:scheduleSync(.1)
end

function ReadwiseBooks:stopSync()
    self:cancelPosition()
    shared.stop_generation=(shared.stop_generation or 0)+1
    shared.stopping=true
    self:stopEpubUpload()
    if shared.worker then shared.worker:cancel() end
    UIManager:unschedule(shared.tick);UIManager:unschedule(shared.page_task)
    shared.running,shared.scheduled,shared.manual,shared.stopping,shared.waiting_online=false,false,false,false,false
end

function ReadwiseBooks:scheduleSync(delay)
    if not (self.state.enabled or shared.manual or self.position_check) or self.suspending or shared.stopping or shared.epub then return end
    UIManager:unschedule(shared.tick)
    shared.scheduled=true
    UIManager:scheduleIn(delay or .5,shared.tick)
end

function ReadwiseBooks:selectHistory(mode,after)
    if self.state.history_range==mode then if after then after(self) end;return end
    self:stopSync()
    local engine=self:ensureEngine()
    local ok=pcall(engine.setHistoryRange,engine,mode)
    if not ok then self:message("Could not save sync history choice. Check settings storage.");return end
    if after then after(self);return end
    self:message("Sync history: "..engine:historyLabel()..". Already uploaded reading is unchanged. "
        ..(self.state.enabled and "Automatic uploads will resume." or "Choose Sync now to continue."))
    if self.state.enabled then self:scheduleSync(.5) end
end

function ReadwiseBooks:showHistoryChoices(after)
    if shared.history_dialog then return end
    if after then self:stopSync() end
    local generation=shared.stop_generation
    local engine=self:ensureEngine()
    local now=os.time()
    local cutoffs,buttons={},{}
    local dialog,update
    local title="Choose sync history. The start date stays fixed."
    if self.state.history_range then title=title.." Current range ("..engine:historyLabel()..")." end
    for _,option in ipairs(HISTORY_OPTIONS) do
        local mode=option.mode
        cutoffs[mode]=engine:historyStart(mode,now)
        buttons[#buttons+1]={{text=option.text,callback=function()
            local resume=shared.stop_generation==generation
            UIManager:close(dialog)
            shared.owner:selectHistory(mode,resume and after or nil)
        end}}
    end
    buttons[#buttons+1]={{text="Cancel",callback=function() UIManager:close(dialog) end}}
    local ButtonDialog=require("ui/widget/buttondialog")
    dialog=ButtonDialog:new{
        title=title.." Estimating pending sessions…",
        buttons=buttons,
        onCloseWidget=function(widget)
            if shared.history_dialog==widget then shared.history_dialog=nil end
            if update then UIManager:unschedule(update) end
            ButtonDialog.onCloseWidget(widget)
        end,
    }
    shared.history_dialog=dialog
    UIManager:show(dialog)

    -- Keep the preview cursor independent of the upload engine's scan.
    local source=require("readwisebooks_source").new(engine.source.path,nil,nil,engine.source.book_keys)
    source.excluded=self.state.excluded
    local estimate=engine:historyEstimator(source,cutoffs,now)
    update=function()
        if shared.history_dialog~=dialog then return end
        local counts
        if shared.stop_generation==generation then
            local ok,result=pcall(estimate)
            if ok then counts=result end
        end
        if counts==false then UIManager:scheduleIn(.01,update);return end
        if counts then
            for index,option in ipairs(HISTORY_OPTIONS) do
                buttons[index][1].text=string.format("%s (~%d)",option.text,counts[option.mode])
            end
        end
        dialog.layout=nil
        dialog:setTitle(title..(counts and " Counts estimate pending sessions from saved reading." or " Session estimates unavailable."))
    end
    UIManager:nextTick(update)
end

function ReadwiseBooks:ensureHistoryChoice(after)
    if self.state.history_range then return true end
    if self.state.enabled or next(self.state.acks or {}) or next(self.state.maps or {})
        or next(self.state.creates or {}) or #(self.state.manifests or {})>0 then
        local engine=self:ensureEngine()
        local ok=pcall(engine.setHistoryRange,engine,"all")
        if not ok then self:message("Could not save sync history choice. Check settings storage.") end
        return ok
    end
    self:showHistoryChoices(after)
    return false
end

function ReadwiseBooks:retryFailedItems()
    if self.state.auth_error then self:message("Replace your Readwise token before retrying authentication.");return end
    self:stopSync()
    local parts={}
    local engine=self:ensureEngine()
    for _,manifest in ipairs(self.state.manifests or {}) do
        for _,part in ipairs(manifest.parts) do if part.uncertain and not part.id and engine:included(part.book,part.start) then parts[#parts+1]=part end end
    end
    if #parts==0 then self:startSync(true);return end
    UIManager:show(require("ui/widget/confirmbox"):new{
        text="Recheck "..#parts.." uncertain reading session(s)? Resend each at most once, only if Readwise has no matching or overlapping session. A delayed earlier upload could still cause a duplicate.",
        ok_text="Check and retry",
        ok_callback=function()
            local owner=shared.owner
            owner:stopSync()
            owner:startSync(true,parts)
        end,
    })
end

function ReadwiseBooks:startSync(interactive,retry_parts)
    if self.suspending or shared.stopping or shared.epub then return end
    if not self.state.enabled and not interactive and not shared.manual then return end
    local token=self.settings:readSetting("token")
    if not token or token=="" then if interactive then self:message("Enter a Readwise token first.") end;return end
    if not self:statisticsEnabled() then self.sync_error="Enable KOReader's Reading statistics plugin and recording before syncing.";if interactive then self:message(self.sync_error) end;return end
    if not self:ensureHistoryChoice(function(owner) owner:startSync(interactive,retry_parts) end) then return end
    if not shared.running and not NetworkMgr:isOnline() then
        if interactive and not shared.waiting_online then
            local generation=shared.stop_generation
            shared.waiting_online=true
            NetworkMgr:runWhenOnline(function()
                if shared.stop_generation==generation and shared.owner then
                    shared.waiting_online=false
                    shared.owner:startSync(true,retry_parts)
                end
            end)
        end
        return
    end
    if interactive then shared.manual=true;self:queuePosition() end
    if shared.step_active then return end
    if not interactive and shared.last_attempt and os.time()-shared.last_attempt<25 and not shared.running then
        self:scheduleSync(25-(os.time()-shared.last_attempt));return
    end
    if not shared.running then
        self:flushStatistics(true)
        self:ensureEngine():begin(retry_parts)
        self.sync_error=nil
        shared.running=true;shared.last_attempt=os.time()
    end
    self:scheduleSync(.1)
end

function ReadwiseBooks:drainStep()
    if shared.epub then return end
    if self.suspending then self:stopSync();return end
    if self.position_check and self.position_check.dialog then return end
    if not (self.state.enabled or shared.manual or self.position_check) then shared.running=false;return end
    if shared.step_active then return end
    if shared.testing or (shared.worker and shared.worker.busy) then self:scheduleSync(.1);return end
    if not self.position_check and not shared.running then self:startSync(false);return end
    if shared.next_request and os.time()<shared.next_request then self:scheduleSync(shared.next_request-os.time());return end
    if self.position_check then return self:checkPosition() end
    if not self:statisticsEnabled() then self:stopSync();self.sync_error="Reading statistics are disabled; sync stopped.";return end
    local engine=self:ensureEngine()
    shared.step_active=true
    resumeRequest(coroutine.create(function()
        local ok,more=pcall(engine.step,engine,shared.manual)
        shared.step_active=false
        local owner=shared.owner
        if not ok then
            owner:stopSync()
            owner.sync_error="Sync stopped to preserve pending work. Check settings storage and plugin compatibility."
            owner:message(owner.sync_error)
            return
        end
        owner.sync_error=engine.last_error
        if engine.did_request then shared.next_request=os.time()+engine.delay end
        if shared.stopping then shared.running=false;return end
        if owner.suspending then owner:stopSync();return end
        if more then owner:scheduleSync(engine.delay)
        else
            shared.running=false
            local notify=shared.manual
            shared.manual,shared.scheduled=false,false
            UIManager:unschedule(shared.tick)
            if not engine.last_error then
                owner.changed_pages,owner.page_scheduled=0,false
                UIManager:unschedule(shared.page_task)
            end
            if notify then
                owner:stopSync()
                local status=owner:currentSyncStatus(true)
                local held=#status.held>0 and ("\n\n"..#status.held..(#status.held==1 and " book on hold." or " books on hold.").." Open Sync status for details.") or ""
                owner:message(status.heading.."\n\n"..status.message..held)
            elseif engine.last_error and not owner.state.auth_error then owner:scheduleSync(30) end
        end
    end))
end

function ReadwiseBooks:currentBook()
    local stats=self.ui.statistics
    if not stats or not stats.doc_md5 or not stats.data then return end
    local meta={md5=stats.doc_md5,title=stats.data.title,authors=stats.data.authors}
    local props=self.ui.doc_settings and self.ui.doc_settings:readSetting("doc_props") or {}
    meta.isbn=props.isbn or (type(props.identifiers)=="string" and props.identifiers:match("[Ii][Ss][Bb][Nn]:?%s*([%dXx%-]+)"))
    local history=require("readwisebooks_history")
    return history.bookkey(meta,history.bookKeys(self.state)),meta
end

function ReadwiseBooks:attachBook()
    self.book_key,self.book_meta=self:currentBook()
    if self.book_key then
        self:ensureEngine().state.meta[self.book_key]=self.book_meta
        self.observed_status=self.ui.doc_settings:readSetting("summary",{}).status
    end
end

function ReadwiseBooks:captureStatus(file,status)
    local key,meta
    if self.ui.document and file==self.ui.document.file then
        key,meta=self:currentBook()
        if status==self.observed_status then return end
        self.observed_status=status
    else
        local settings=require("docsettings"):open(file)
        local stats=settings:readSetting("stats",{})
        meta={md5=settings:readSetting("partial_md5_checksum"),title=stats.title,authors=stats.authors}
        if not meta.md5 then return end
        local history=require("readwisebooks_history")
        key=history.bookkey(meta,history.bookKeys(self.state))
    end
    if key and status=="complete" then
        local engine=self:ensureEngine()
        engine.state.meta[key]=meta
        engine:complete(key,os.time(),self.ui.document and file==self.ui.document.file)
        self:scheduleSync(.5)
    end
end

function ReadwiseBooks:onReaderReady()
    UIManager:nextTick(function()
        if self.closed or shared.owner~=self then return end
        self:attachBook()
        self:queuePosition()
        if self.position_check then self:scheduleSync(.5)
        elseif self.state.enabled then self:startSync(false) end
    end)
end
function ReadwiseBooks:onPageUpdate(page)
    if not page or page==self.last_page then return end
    if self.last_page and self.book_key and self:statisticsEnabled() then
        local stats=self.ui.statistics
        local entries=stats and stats.page_stat[self.last_page]
        local since=entries and entries[#entries] and entries[#entries][1] or os.time()
        local engine=self:ensureEngine()
        local ok=pcall(engine.reading,engine,self.book_key,since)
        if not ok then self.sync_error="Reading marker could not be saved. Check settings storage.";return end
        self.changed_pages=(self.changed_pages or 0)+1
        local threshold=self.settings:readSetting("pages_before_update",0)
        if self.state.enabled and threshold>0 and (self.page_scheduled or self.changed_pages>=threshold) then
            self.page_scheduled=true
            UIManager:unschedule(shared.page_task);UIManager:scheduleIn(10,shared.page_task)
        end
    end
    self.last_page=page
end
function ReadwiseBooks:onNetworkConnected()
    self:queuePosition()
    self:scheduleSync(.5)
end
function ReadwiseBooks:onNetworkDisconnecting()
    self:flushStatistics()
    self:stopSync()
end
function ReadwiseBooks:onResume()
    self.suspending=false
    self:queuePosition()
    self:scheduleSync(1)
end
function ReadwiseBooks:onSuspend()
    if self.suspending then return end
    self.suspending=true
    self:stopSync()
    local saved=pcall(self.persistSync,self,true)
    UIManager:unschedule(shared.tick)
    shared.running,shared.scheduled=false,false
    if not saved then self.sync_error="Sync bookkeeping could not be saved before suspend. Check settings storage.";return end
end
function ReadwiseBooks:onCloseDocument()
    local stats=self.ui.statistics
    local entries=stats and stats.page_stat and stats.page_stat[stats.curr_page]
    local tuple=entries and entries[#entries]
    local recording=self:statisticsEnabled()
    local book=self.book_key
    self.closed=true
    self:cancelPosition()
    UIManager:unschedule(shared.page_task)
    -- Native close finalizes its active page; deferred work runs after that handler.
    UIManager:nextTick(function()
        -- Keep the tuple reference: native persistence replaces its volatile page table.
        if recording and book and tuple and tuple[2]>0 then
            local engine=self:ensureEngine()
            local ok=pcall(engine.reading,engine,book,tuple[1])
            if not ok then self.sync_error="Reading marker could not be saved. Check settings storage.";return end
        end
        if shared.engine then shared.engine:rescan() end
        for _,event in ipairs(self.state.completions or {}) do
            if event.book==self.book_key then event.wait_for_close=nil end
        end
        local ok=pcall(self.persistSync,self,true)
        if ok and shared.owner then shared.owner:scheduleSync(.5) end
    end)
end
function ReadwiseBooks:onSaveSettings()
    local ok=pcall(self.persistSync,self,true)
    if not ok then self.sync_error="Sync bookkeeping could not be saved. Check settings storage." end
end

function ReadwiseBooks:currentSyncStatus(skip_network_check)
    local online
    if not skip_network_check then online=NetworkMgr:isOnline() end
    local engine=self:ensureEngine()
    return engine:status{running=shared.running or shared.step_active,scheduled=shared.scheduled or shared.waiting_online,online=online,
        statistics_enabled=self:statisticsEnabled(),error=self.sync_error}
end

function ReadwiseBooks:showQueue()
    local status=self:currentSyncStatus()
    local lines={status.heading,"",status.message}
    if #status.held>0 then
        lines[#lines+1]="\nOn hold: "..#status.held..(#status.held==1 and " book" or " books")
        for _,item in ipairs(status.held) do
            lines[#lines+1]="\n"..item.title
            for _,reason in ipairs(item.reasons) do lines[#lines+1]="- "..reason end
        end
        lines[#lines+1]="\nHeld reading stays on your device. It is not discarded or blindly sent again."
    end
    lines[#lines+1]="\nReopen this window to refresh."
    local screen=require("device").screen
    UIManager:show(InfoMessage:new{text=table.concat(lines,"\n"),show_icon=false,
        width=math.floor(screen:getWidth()*.9),height=#status.held>0 and math.floor(screen:getHeight()*.75) or nil})
end

function ReadwiseBooks:bookExclusions()
    local engine=self:ensureEngine()
    local rows,err=engine.source:listBooks()
    if not rows then return {{text=err,enabled=false}} end
    local books,items,seen={},{},{}
    for _,row in ipairs(rows) do
        if not seen[row.book] then
            books[#books+1]={key=row.book,title=row.title or "Untitled book"}
            seen[row.book]=true
        end
    end
    table.sort(books,function(a,b) if a.title==b.title then return a.key<b.key end;return a.title<b.title end)
    for _,book in ipairs(books) do
        local key=book.key
        items[#items+1]={text=book.title,checked_func=function() return self.state.excluded[key]==true end,
            callback=function()
                self:stopSync()
                local exclude=not self.state.excluded[key]
                local ok=pcall(engine.setExcluded,engine,key,exclude)
                if not ok then self:message("Could not save book exclusion. Check settings storage.");return end
                local message=exclude and "Book excluded. Queued reading is kept; existing Readwise records are unchanged."
                    or "Book included. Its pending reading is eligible again."
                if self.state.enabled then self:scheduleSync(.5)
                else message=message.." Choose Sync now to continue." end
                self:message(message)
            end}
    end
    if #items==0 then items[1]={text="No books in Reading statistics. Read a book with statistics enabled, then reopen this list.",enabled=false} end
    return items
end

function ReadwiseBooks:bookChoices()
    local engine=self:ensureEngine()
    local items={}
    for key,choice in pairs(engine.choices) do
        local bookkey=key
        local candidates={}
        for _,book in ipairs(choice.candidates) do
            local id=book.id
            local origin=(book.creation_origin=="uploaded_ebook" or book.creation_origin=="bookstore_ebook") and "Owned ebook" or "API/catalog copy"
            candidates[#candidates+1]={text=tostring(book.title).." / "..tostring(book.author).." — "..origin.." / "..tostring(book.status or "unknown shelf").." ["..id.."]",
                enabled=book.status~="deleted",callback=function() engine:choose(bookkey,id);shared.running=false;self:startSync(true) end}
        end
        items[#items+1]={text=choice.title,sub_item_table=candidates}
    end
    if #items==0 then items[1]={text="No choices pending. Run Sync now to scan history.",enabled=false} end
    return items
end

function ReadwiseBooks:editPageThreshold()
    local dialog
    dialog=InputDialog:new{title="Upload after changed pages (0 disables)",input_type="number",
        input=tostring(self.settings:readSetting("pages_before_update",0)),buttons={{
            {text="Cancel",callback=function() UIManager:close(dialog) end},
            {text="Save",callback=function()
                local n=tonumber(dialog:getInputText())
                if not n or n<0 or n%1~=0 or n>10000 then self:message("Enter a whole number from 0 to 10000.");return end
                local previous=self.settings:readSetting("pages_before_update")
                self.settings:saveSetting("pages_before_update",n)
                local ok=pcall(self.persistSync,self)
                if not ok then
                    self.settings:saveSetting("pages_before_update",previous)
                    self:message("Could not save the page-change threshold. Check settings storage and retry.");return
                end
                UIManager:close(dialog)
            end},
        }}}
    UIManager:show(dialog);dialog:onShowKeyboard()
end

return ReadwiseBooks
