return function(test, equal)
    local shown, scheduled, values, network_calls = {}, {}, { token = "old-token", enabled = false, acknowledgments = { row = 42 } }, 0
    local saved, probe_token, probe_error,durable = {}, nil, false
    local online, api_calls,deferred_online = true, 0
    local online_checks=0
    local save_error,primary_missing=false,false
    local job,in_worker,request_handler
    local native_books,native_books_error={},nil
    local sync_action
    local function listNativeBooks()
        if native_books_error then return nil,native_books_error end
        return native_books
    end
    local function finishRequest()
        local pending=assert(job,"expected an in-flight request")
        job=nil;in_worker=true
        local ok,result,err,status,retry=pcall(pending.task)
        in_worker=false
        if not ok then result,err=nil,"Background request failed" end
        pending.worker.busy=false
        pending.callback(result,err,status,retry)
    end
    local function widget()
        return { new = function(_, value)
            value.onShowKeyboard = function() end
            return value
        end }
    end
    local settings = {
        readSetting = function(_, key) return values[key] end,
        saveSetting = function(_, key, value) values[key] = value end,
        flush = function()
            if save_error then error("Fixture write failed") end
            if values.sync then durable=require("json").decode(require("json").encode(values.sync)) end
        end,
    }
    local function tableEquals(a,b)
        if a==b then return true end
        if type(a)~="table" or type(b)~="table" then return false end
        for key,value in pairs(a) do if not tableEquals(value,b[key]) then return false end end
        for key in pairs(b) do if a[key]==nil then return false end end
        return true
    end
    local stubs = {
        util = { tableEquals = tableEquals },
        datastorage = { getSettingsDir = function() return "settings" end },
        dispatcher = { registerAction = function(_,id,action)
            equal(id,"readwisebooks_sync")
            sync_action=action
        end },
        luasettings = { open = function(_, filename) equal(filename, "settings/readwisebooks.lua"); return settings end },
        readwisebooks_settings = {
            open=function(_,filename) equal(filename,"settings/readwisebooks.lua");return settings end,
            readPrimary=function(_,filename)
                equal(filename,"settings/readwisebooks.lua")
                assert(not primary_missing,"Primary settings missing")
                return {sync=durable}
            end,
        },
        ["ui/widget/infomessage"] = widget(),
        ["ui/widget/inputdialog"] = widget(),
        ["ui/widget/confirmbox"] = widget(),
        ["ui/event"] = {new=function(_,name,target) return {name=name,target=target} end},
        ["ui/widget/buttondialog"] = {
            new=function(_,dialog)
                dialog.setTitle=function(self,title) self.title=title end
                return dialog
            end,
            onCloseWidget=function() end,
        },
        ["ui/widget/container/widgetcontainer"] = { extend = function(_, value) return value end },
        ["ui/uimanager"] = {
            show = function(_, value) shown[#shown + 1] = value end,
            close = function(_,value) if value.onCloseWidget then value:onCloseWidget() end end,
            nextTick = function(_, fn) scheduled[#scheduled + 1] = fn end,
            scheduleIn = function(_, delay,fn) scheduled[#scheduled+1]=fn end,
            unschedule = function() end,
        },
        ["ui/network/manager"] = {
            runWhenOnline = function(_, fn)
                network_calls=network_calls+1
                if deferred_online then deferred_online[#deferred_online+1]=fn else fn() end
            end,
            isOnline = function() online_checks=online_checks+1;return online end,
        },
        ["ui/widget/booklist"] = { setBookInfoCacheProperty = function() end },
        device = {model="Test Reader",screen={getWidth=function() return 720 end,getHeight=function() return 1280 end}},
        readwisebooks_source = { new = function()
            return { scan=function() return {},nil,nil,true end,load=function() return {} end,
                listBooks=listNativeBooks }
        end },
        version = { getShortVersion = function() return "v2026.07.1" end },
        gettext = function(value) return value end,
        readwisebooks_worker={new=function()
            return {
                run=function(worker,task,callback,deadline)
                    assert(not job,"requests must not overlap")
                    worker.busy=true;job={worker=worker,task=task,callback=callback,deadline=deadline}
                end,
                cancel=function(worker)
                    if not job then return end
                    local pending=job;job=nil;worker.busy=false
                    pending.callback(nil,"Request interrupted")
                end,
            }
        end},
        readwisebooks_http = { request=function(_,method,path,body)
            assert(in_worker,"HTTP must not run on the UI thread")
            api_calls=api_calls+1
            if request_handler then return request_handler(method,path,body) end
            return {results={},next=require("json").util.null}
        end,probe = function(token)
            assert(in_worker,"connection test must not run on the UI thread")
            probe_token = token
            if probe_error then error("old-token") end
            return true
        end },
    }
    for name, value in pairs(stubs) do saved[name] = package.loaded[name]; package.loaded[name] = value end
    local plugin = dofile("main.lua")
    plugin.version = "9.8.7" -- KOReader copies version from the plugin metadata.
    plugin.ui = { menu = { registerToMainMenu = function(_, registered) equal(registered, plugin) end } }
    test("startup registers menu without network traffic", function()
        plugin:init()
        equal(network_calls, 0)
        local menu = {}
        plugin:addToMainMenu(menu)
        assert(menu.readwisebooks)
        for _, item in ipairs(menu.readwisebooks.sub_item_table) do
            if item.text == "About this build" then
                item.callback()
                assert(shown[#shown].text:find("Readwise Books " .. plugin.version, 1, true))
                return
            end
        end
        error("Missing About this build menu item")
    end)
    test("sync receives KOReader's detected device model",function()
        equal(plugin:ensureEngine().device.model,"Test Reader")
        equal(network_calls,0)
    end)
    test("sync startup flush skips placeholders and still writes finished pages",function()
        local writes=0
        local page={1000,0}
        plugin.ui.statistics={settings={is_enabled=true},page_stat={{page}},
            insertDB=function() writes=writes+1 end}
        plugin:flushStatistics(true)
        equal(writes,0)
        page[2]=20
        plugin:flushStatistics(true)
        equal(writes,1)
        plugin.ui.statistics=nil
    end)
    test("suspend does not request connectivity in either upload mode",function()
        local before=network_calls
        online=false
        for _,enabled in ipairs{false,true} do
            plugin.state.enabled=enabled
            plugin:onSuspend()
            equal(network_calls,before)
            plugin:onResume()
        end
        plugin.state.enabled,online=false,true
    end)
    test("book choices identify owned ebooks, catalog copies, shelves and IDs",function()
        local ensure,startSync=plugin.ensureEngine,plugin.startSync
        local selected,restarted
        plugin.ensureEngine=function() return {choices={a={title="Title",candidates={
            {id=8870437,title="Title",author="Author",creation_origin="uploaded_ebook",status="finished"},
            {id=9,title="Title",author="Author",creation_origin="bookstore_ebook",status="currently_reading"},
            {id=8,title="Title",author="Author",creation_origin="api",status="want_to_read"},
            {id=7,title="Title",author="Author",status="deleted"},
        }}},choose=function(_,key,id) equal(key,"a");selected=id end} end
        plugin.startSync=function(_,manual) restarted=manual end
        local choices=plugin:bookChoices()[1].sub_item_table
        assert(choices[1].text:find("Owned ebook",1,true) and choices[1].text:find("finished",1,true) and choices[1].text:find("8870437",1,true))
        assert(choices[2].text:find("Owned ebook",1,true) and choices[2].text:find("currently_reading",1,true))
        assert(choices[3].text:find("API/catalog copy",1,true) and choices[3].text:find("want_to_read",1,true))
        equal(choices[4].enabled,false)
        choices[1].callback();equal(selected,8870437);equal(restarted,true)
        plugin.ensureEngine,plugin.startSync=ensure,startSync
    end)
    test("token replacement preserves unrelated sync state", function()
        plugin:editToken()
        local dialog = shown[#shown]
        equal(dialog.text_type, "password")
        dialog.getInputText = function() return "  replacement-token  " end
        dialog.buttons[1][2].callback()
        equal(values.token, "replacement-token")
        equal(values.acknowledgments.row, 42)
        equal(values.enabled, false)
    end)
    test("failed token save preserves the previous token and leaves the dialog usable",function()
        local before=values.token
        plugin:editToken();local dialog=shown[#shown]
        dialog.getInputText=function() return "unsaved-token" end
        save_error=true;dialog.buttons[1][2].callback();save_error=false
        equal(values.token,before)
        assert(shown[#shown].text:find("Could not save",1,true))
    end)
    test("failed page-threshold save preserves the previous preference",function()
        local before=values.pages_before_update
        plugin:editPageThreshold();local dialog=shown[#shown]
        dialog.getInputText=function() return "9" end
        save_error=true;dialog.buttons[1][2].callback();save_error=false
        equal(values.pages_before_update,before)
        assert(shown[#shown].text:find("Could not save",1,true))
    end)
    test("primary settings verification cannot silently accept backup state",function()
        primary_missing=true
        assert(not pcall(plugin.persistSync,plugin))
        plugin:onSaveSettings()
        assert(plugin.sync_error:find("could not be saved",1,true))
        primary_missing=false;plugin.sync_error=nil
        plugin:persistSync()
    end)
    test("unchanged suspend and close skip the settings write",function()
        local revision=durable.revision
        plugin:onSuspend()
        plugin:onResume()
        plugin:onSaveSettings()
        plugin:onCloseDocument()
        scheduled[#scheduled]()
        equal(durable.revision,revision)
        plugin.closed=nil
    end)
    test("close still persists release of a saved completion",function()
        local event={book="closing-book",time=1000,wait_for_close=true}
        plugin.state.completions[1]=event
        plugin.book_key=event.book
        plugin:persistSync()
        assert(durable.completions[1].wait_for_close)
        plugin:onCloseDocument()
        scheduled[#scheduled]()
        equal(durable.completions[1].wait_for_close,nil)
        plugin.state.completions[1],plugin.book_key,plugin.closed=nil,nil,nil
        plugin:persistSync()
    end)
    test("connection probe is deferred until after progress is painted", function()
        plugin:testConnection()
        equal(probe_token, nil)
        scheduled[#scheduled]()
        equal(probe_token,nil)
        finishRequest()
        equal(probe_token, "replacement-token")
        assert(shown[#shown].text:find("successful"))
        assert(not shown[#shown].text:find("MCP"))
        assert(shown[#shown].text:find("Plugin: " .. plugin.version, 1, true))
        assert(shown[#shown].text:find("v2026.07.1", 1, true))
    end)
    test("unexpected probe exceptions do not expose credentials", function()
        probe_error = true
        plugin:testConnection()
        scheduled[#scheduled]()
        finishRequest()
        assert(not shown[#shown].text:find("old-token"))
        assert(shown[#shown].text:find("failed"))
    end)
    test("empty token prevents connectivity requests", function()
        values.token = ""
        local before = network_calls
        plugin:testConnection()
        equal(network_calls, before)
    end)
    local old_reader=G_reader_settings
    G_reader_settings={readSetting=function(_,_,default) return default end}
    local old_time,now=os.time,os.time()
    os.time=function(date) if date then return old_time(date) end;return now end
    local function step() now=now+31;plugin:drainStep() end
    test("first automatic enable waits for a history choice instead of silently uploading everything",function()
        values.token="replacement-token"
        plugin:toggleSync()
        equal(plugin.state.enabled,false);equal(job,nil)
        local dialog=shown[#shown]
        assert(dialog.title:find("history",1,true))
        dialog.buttons[5][1].callback()
        equal(plugin.state.history_range,nil)
    end)
    test("first sync asks for history before any request and cancel keeps it unchosen",function()
        values.token="replacement-token"
        local before,lookups=api_calls,online_checks
        assert(sync_action.general)
        assert(plugin["on"..sync_action.event](plugin))
        local dialog=shown[#shown]
        scheduled[#scheduled]()
        assert(dialog.title:find("estimate pending sessions",1,true))
        equal(dialog.buttons[1][1].text,"Future only (from now) (~0)")
        equal(dialog.buttons[4][1].text,"Entire history (~0)")
        equal(job,nil);equal(api_calls,before)
        equal(online_checks,lookups)
        dialog.buttons[5][1].callback()
        equal(plugin.state.history_range,nil);equal(plugin.state.enabled,false)
    end)
    test("manual sync works with automatic uploads off and stops when finished", function()
        values.token="replacement-token"
        assert(not plugin.state.enabled)
        plugin:startSync(true)
        shown[#shown].buttons[4][1].callback() -- Explicitly choose entire history.
        local checks=online_checks
        for _=1,10 do step();if job then finishRequest() end;if plugin:ensureEngine().check_complete then break end end
        equal(online_checks,checks)
        equal(plugin.state.enabled,false)
        equal(job,nil)
        assert(shown[#shown].text:find("nothing is uploading",1,true))
        local before,queued=api_calls,#scheduled
        plugin:onNetworkConnected();plugin:onResume();step()
        equal(api_calls,before);equal(#scheduled,queued)
    end)
    test("enable schedules background draining; pause retains completion work", function()
        local before=api_calls
        plugin:toggleSync()
        assert(plugin.state.enabled)
        plugin:ensureEngine():complete("a",1000)
        plugin:toggleSync()
        equal(plugin.state.enabled,false)
        equal(#plugin.state.completions,1)
        scheduled[#scheduled]()
        equal(api_calls,before)
    end)
    test("network reconnect schedules work only while enabled", function()
        local before=#scheduled
        plugin:onNetworkConnected()
        equal(#scheduled,before)
        plugin.state.enabled=true
        plugin:onNetworkConnected()
        assert(#scheduled>before)
    end)
    test("native completion capture is immediate, explicit, and duplicate-safe",function()
        plugin.ui.document={file="fixture.epub"}
        plugin.ui.statistics={doc_md5="digest",data={title="Title",authors="Author"},settings={is_enabled=true},page_stat={}}
        plugin.ui.doc_settings={readSetting=function() return {status="reading"} end}
        plugin:attachBook()
        local before=#plugin.state.completions
        stubs["ui/widget/booklist"].setBookInfoCacheProperty("fixture.epub","status","complete")
        equal(#plugin.state.completions,before+1)
        stubs["ui/widget/booklist"].setBookInfoCacheProperty("fixture.epub","status","complete")
        equal(#plugin.state.completions,before+1)
    end)
    test("page triggers count changed pages and debounce repeated changes",function()
        values.pages_before_update=2
        plugin.last_page=nil
        local before=#scheduled
        plugin:onPageUpdate(1);plugin:onPageUpdate(1)
        equal(#scheduled,before)
        plugin:onPageUpdate(2)
        equal(#scheduled,before)
        plugin:onPageUpdate(3)
        equal(#scheduled,before+1)
        plugin:onPageUpdate(4)
        equal(#scheduled,before+2)
    end)
    test("single-page close records only reading finalized by native statistics",function()
        local tuple={1000,0}
        plugin.closed=nil
        plugin.ui.statistics={doc_md5="single-page",data={title="Single page",authors="Author"},
            curr_page=1,settings={is_enabled=true},page_stat={[1]={tuple}},
            onPageUpdate=function() error("plugin must not manufacture a native page turn") end}
        plugin:attachBook()
        local key=plugin.book_key
        assert(not plugin.state.readthroughs[key])
        plugin:onCloseDocument()
        local after_native_close=scheduled[#scheduled]
        assert(not plugin.state.readthroughs[key])
        tuple[2]=20 -- Native close finalizes this tuple, then clears its volatile table.
        plugin.ui.statistics.page_stat={}
        after_native_close()
        equal(plugin.state.readthroughs[key][1].start,1000)
        equal(durable.readthroughs[key][1].start,1000)
    end)
    test("short visits do not invent reading; manual mode keeps finalized reading",function()
        for _,enabled in ipairs{true,false} do
            plugin.state.enabled=enabled
            plugin.closed=nil
            plugin.ui.statistics={doc_md5=enabled and "short-page" or "paused-page",data={title="Title",authors="Author"},
                curr_page=1,settings={is_enabled=true},page_stat={[1]={{1000,enabled and 0 or 20}}}}
            plugin:attachBook()
            local key=plugin.book_key
            plugin:onCloseDocument()
            scheduled[#scheduled]()
            if enabled then assert(not plugin.state.readthroughs[key])
            else equal(plugin.state.readthroughs[key][1].start,1000) end
        end
        plugin.state.enabled=true
    end)
    test("queue popup replaces technical counters with a clear status and held-book list",function()
        local engine=plugin:ensureEngine()
        engine:begin()
        engine.state.enabled=true
        engine.state.completions,engine.state.manifests,engine.state.creates={},{},{}
        for n=1,15 do
            local key="held"..n
            engine.state.meta[key]={title=string.format("Held book %02d",n)}
            engine.state.errors[key]="Backwards navigation needs API validation; source retained."
        end
        local before=api_calls
        plugin:showQueue()
        local dialog=shown[#shown]
        assert(dialog.text:find("On hold: 15 books",1,true))
        assert(dialog.text:find("Held book 15",1,true))
        assert(not dialog.text:find("Acknowledged native rows",1,true))
        assert(not dialog.text:find("API validation",1,true))
        assert(dialog.height and dialog.height<=1280)
        equal(api_calls,before)
    end)
    test("a single long held-book entry scrolls instead of shrinking its text",function()
        local engine=plugin:ensureEngine()
        engine.state.errors={a="Backwards navigation needs API validation; source retained."}
        engine.state.meta.a={title=string.rep("Long book title ",30)}
        plugin:showQueue()
        assert(shown[#shown].height,"held items must remain readable even for one long entry")
    end)
    test("reenabling sync cannot reuse a caught-up check from before the pause",function()
        local engine=plugin:ensureEngine()
        engine:begin()
        plugin:startSync(true)
        for _=1,10 do
            step()
            if job then finishRequest() end
            if engine.check_complete then break end
        end
        equal(engine:status({}).heading,"Caught up")
        plugin:toggleSync()
        equal(plugin.state.enabled,false)
        plugin:toggleSync()
        plugin:showQueue()
        assert(not shown[#shown].text:find("^Caught up"),"reading accumulated during pause needs a fresh check")
    end)
    local function startLibraryRequest()
        local completions=plugin.state.completions
        completions[#completions+1]={book="library-request-fixture",time=now}
        plugin:startSync(true)
        for _=1,10 do
            step()
            if job then break end
        end
        completions[#completions]=nil
        assert(job)
    end
    test("sync yields during HTTP and repeated triggers cannot overlap its request",function()
        plugin.state.enabled=true
        startLibraryRequest()
        local before=api_calls
        plugin:startSync(true);step();plugin:onNetworkConnected()
        equal(api_calls,before)
        plugin:showQueue()
        assert(shown[#shown].text:find("^Working"))
        finishRequest()
        equal(api_calls,before+1)
        for _=1,10 do
            if plugin:ensureEngine().check_complete then break end
            step();if job then finishRequest() end
        end
    end)
    test("pausing and suspending cancel background requests without late work",function()
        startLibraryRequest()
        plugin:toggleSync()
        equal(job,nil);equal(plugin.state.enabled,false)
        local before=api_calls
        plugin:drainStep();equal(api_calls,before)
        plugin:toggleSync();startLibraryRequest()
        plugin:onSuspend()
        equal(job,nil)
        plugin:drainStep();equal(api_calls,before)
        plugin:onResume()
    end)
    local function pendingUpload(key)
        local engine=plugin:ensureEngine()
        local row={rowid=1,key=key,book=key,title="Worker test",authors="Author",md5=key,
            start_time=now-100,duration=20,page=1,total_pages=100}
        engine.state.maps[key]=8
        engine.source={scan=function() return {row},nil,nil,true end,load=function() return {[1]=row} end,listBooks=listNativeBooks}
        request_handler=function(method,path)
            if method=="GET" and path:find("/books",1,true) then
                return {results={{id=8,title="Worker test",author="Author",status="finished"}},next=require("json").util.null}
            elseif method=="GET" then return {results={},next=require("json").util.null} end
            return {results={{status="created",session_id=99}}}
        end
        plugin:startSync(true)
        for _=1,100 do
            step()
            if job then
                for _,manifest in ipairs(engine.state.manifests) do
                    for _,part in ipairs(manifest.parts) do if part.uncertain then return engine,part end end
                end
                finishRequest()
            end
        end
        error("upload did not reach its background request")
    end
    test("background upload preserves reading saved while its response is pending",function()
        local engine,part=pendingUpload("async-row")
        assert(durable.manifests[1].parts[1].uncertain)
        engine:reading("concurrent-book",now)
        finishRequest()
        equal(part.id,99)
        assert(engine.state.acks["async-row"])
        equal(engine.state.readthroughs["concurrent-book"][1].start,now)
        for _=1,20 do if engine.check_complete then break end;step();if job then finishRequest() end end
    end)
    test("cancelled background POST keeps its uncertainty and never blindly resends",function()
        local engine,part=pendingUpload("cancelled-row")
        plugin:toggleSync()
        assert(part.uncertain and not part.id and not engine.state.acks["cancelled-row"])
        assert(durable.manifests[1].parts[1].uncertain)
        equal(job,nil)
        plugin:toggleSync();plugin:startSync(true)
        local posts=0
        local handler=request_handler
        request_handler=function(method,...)
            if method=="POST" then posts=posts+1 end
            return handler(method,...)
        end
        for _=1,30 do step();if job then finishRequest() end;if engine.check_complete then break end end
        equal(posts,0)
        assert(part.uncertain and engine.state.errors["cancelled-row"])
    end)
    test("disconnect cancels requests and suspend also cancels a paused connection test",function()
        startLibraryRequest()
        plugin:onNetworkDisconnecting()
        equal(job,nil)
        plugin:toggleSync()
        probe_error=false
        plugin:testConnection()
        scheduled[#scheduled]();assert(job)
        plugin:onSuspend()
        equal(job,nil)
        plugin:onResume()
    end)
    test("manual sync reports held items and leaves no automatic follow-up",function()
        assert(not plugin.state.enabled)
        plugin:startSync(true)
        for _=1,30 do step();if job then finishRequest() end;if plugin:ensureEngine().check_complete then break end end
        local report=shown[#shown].text
        assert(report:find("No uploads are running",1,true) and report:find("on hold",1,true))
        local before=api_calls
        plugin:onNetworkConnected();plugin:onResume();step()
        equal(api_calls,before);equal(job,nil)
    end)
    test("a failed manual check stops instead of scheduling a background retry",function()
        request_handler=function() return nil,"offline" end
        startLibraryRequest();finishRequest()
        assert(shown[#shown].text:find("No uploads are running",1,true))
        local before,queued=api_calls,#scheduled
        plugin:onNetworkConnected();plugin:onResume();step()
        equal(api_calls,before);equal(#scheduled,queued);equal(job,nil)
    end)
    test("stopping a manual run keeps automatic uploads off",function()
        startLibraryRequest()
        plugin:stopSync()
        equal(job,nil);equal(plugin.state.enabled,false)
        local before=api_calls
        plugin:onResume();step();equal(api_calls,before)
    end)
    test("manual mode records finished-book events without uploading",function()
        plugin.observed_status="reading"
        local count=#plugin.state.completions
        plugin:captureStatus("fixture.epub","complete")
        equal(#plugin.state.completions,count+1)
        equal(plugin.state.enabled,false);equal(job,nil)
        assert(durable.completions[#durable.completions].time)
    end)
    test("stopping cancels a manual sync waiting for connectivity",function()
        online=false;deferred_online={}
        plugin:startSync(true)
        equal(#deferred_online,1)
        plugin:stopSync()
        local queued=#scheduled
        online=true
        deferred_online[1]()
        equal(job,nil);equal(#scheduled,queued)
        step();equal(job,nil)
        deferred_online=nil
    end)
    test("retrying uncertain uploads requires confirmation and ordinary sync cannot resend",function()
        local engine=plugin:ensureEngine()
        engine.state.completions={}
        local posts=0
        request_handler=function(method,path)
            if method=="GET" and path:find("/books",1,true) then
                return {results={{id=8,title="Worker test",author="Author",status="finished"}},next=require("json").util.null}
            elseif method=="GET" then return {results={},next=require("json").util.null} end
            posts=posts+1;return {results={{status="created",session_id=101}}}
        end
        plugin:retryFailedItems()
        local confirm=shown[#shown]
        assert(confirm.ok_callback and confirm.text:find("uncertain",1,true))
        equal(job,nil);equal(posts,0)
        plugin:startSync(true)
        for _=1,30 do step();if job then finishRequest() end;if engine.check_complete then break end end
        equal(posts,0)
        plugin:retryFailedItems()
        online=false;deferred_online={}
        shown[#shown].ok_callback()
        equal(#deferred_online,1);equal(job,nil)
        online=true;deferred_online[1]();deferred_online=nil
        for _=1,30 do step();if job then finishRequest() end;if engine.check_complete then break end end
        equal(posts,1);assert(engine.state.acks["cancelled-row"])
        equal(plugin.state.enabled,false)
    end)
    test("reading status toggle defaults on and persists independently of automatic uploads",function()
        local menu={};plugin:addToMainMenu(menu)
        local option
        for _,item in ipairs(menu.readwisebooks.sub_item_table) do
            if item.text=="Mark new books as reading" then option=item end
        end
        assert(option and option.checked_func())
        local before=api_calls
        option.callback();equal(option.checked_func(),false);equal(durable.auto_reading_status,false)
        equal(plugin.state.enabled,false);equal(job,nil);equal(api_calls,before)
        option.callback();assert(option.checked_func() and durable.auto_reading_status)
        equal(plugin.state.enabled,false);equal(api_calls,before)
    end)
    test("finished status toggle persists separately and keeps captured completion dates",function()
        local menu={};plugin:addToMainMenu(menu)
        local option
        for _,item in ipairs(menu.readwisebooks.sub_item_table) do if item.text=="Mark books as finished" then option=item end end
        assert(option and option.checked_func())
        local JSON=require("json")
        local before,events,reading=api_calls,JSON.encode(plugin.state.completions),plugin.state.auto_reading_status
        option.callback();equal(option.checked_func(),false);equal(durable.auto_finished_status,false)
        equal(JSON.encode(plugin.state.completions),events);equal(plugin.state.auto_reading_status,reading)
        equal(plugin.state.enabled,false);equal(job,nil);equal(api_calls,before)
        option.callback();assert(option.checked_func() and durable.auto_finished_status)
        equal(JSON.encode(plugin.state.completions),events);equal(api_calls,before)
    end)
    test("public feed toggle defaults off and records a fresh cutoff without starting sync",function()
        local menu={};plugin:addToMainMenu(menu)
        local option
        for _,item in ipairs(menu.readwisebooks.sub_item_table) do
            if item.text=="Post future sessions to public feed" then option=item end
        end
        assert(option);equal(option.checked_func(),false)
        local before,lookups=api_calls,online_checks
        option.callback()
        equal(option.checked_func(),true);equal(durable.public_feed_after,now)
        local first_cutoff=now
        option.callback()
        equal(option.checked_func(),false);equal(durable.public_feed_after,nil)
        now=first_cutoff+100
        option.callback();equal(durable.public_feed_after,now)
        option.callback()
        save_error=true;option.callback();save_error=false
        equal(option.checked_func(),false);equal(durable.public_feed_after,nil)
        equal(plugin.state.enabled,false);equal(job,nil);equal(api_calls,before);equal(online_checks,lookups)
    end)
    test("book exclusions are selectable, persisted and absent from held status",function()
        local key="md5:guide"
        native_books={{book=key,title="KOReader Quickstart Guide"}}
        plugin.state.meta[key]={title="KOReader Quickstart Guide",authors="N/A",md5="guide"}
        plugin.state.errors[key]="Missing native title/author"
        local items=plugin:bookExclusions()
        local guide
        for _,item in ipairs(items) do if item.text:find("KOReader Quickstart Guide",1,true) then guide=item end end
        assert(guide and not guide.checked_func())
        guide.callback()
        assert(guide.checked_func() and durable.excluded[key])
        plugin:showQueue()
        assert(not shown[#shown].text:find("KOReader Quickstart Guide",1,true))
        assert(shown[#shown].text:find("1 book excluded",1,true))
        equal(job,nil);equal(plugin.state.enabled,false)
        guide.callback();assert(not guide.checked_func() and not durable.excluded[key])
    end)
    test("exclusion menu refreshes native titles and hides removed books without erasing saved exclusions",function()
        local key="md5:guide"
        plugin.state.excluded[key]=true
        local before=api_calls
        native_books={{book=key,title="Updated guide"},{book="md5:new",title="A new book"}}
        local items=plugin:bookExclusions()
        equal(#items,2);equal(items[1].text,"A new book");equal(items[2].text,"Updated guide")
        assert(items[2].checked_func())
        native_books={}
        items=plugin:bookExclusions();equal(#items,1);equal(items[1].enabled,false)
        assert(plugin.state.excluded[key] and plugin.state.meta[key])
        native_books={{book=key,title="Returned guide"}}
        items=plugin:bookExclusions();equal(#items,1);assert(items[1].checked_func())
        equal(api_calls,before);equal(job,nil)
        plugin.state.excluded[key]=nil
    end)
    test("unavailable native history gives a disabled error instead of stale exclusion entries",function()
        native_books_error="Cannot read native statistics."
        local items=plugin:bookExclusions()
        equal(#items,1);equal(items[1].enabled,false)
        equal(items[1].text,native_books_error)
        native_books_error=nil
    end)
    test("upgrades with existing upload state retain entire history without a setup prompt",function()
        plugin.state.history_range,plugin.state.history_start=nil,nil
        assert(next(plugin.state.acks))
        local before=#shown
        assert(plugin:ensureHistoryChoice(function() error("must not prompt") end))
        equal(#shown,before);equal(plugin.state.history_range,"all");equal(plugin.state.history_start,0)
    end)
    test("history menu changes stop current work, persist the cutoff and leave automatic uploads off",function()
        startLibraryRequest()
        local menu={}
        plugin:addToMainMenu(menu)
        local history
        for _,item in ipairs(menu.readwisebooks.sub_item_table) do
            if item.text=="Sync history" then history=item;break end
        end
        history.callback()
        local dialog=shown[#shown]
        assert(job)
        dialog.buttons[1][1].callback()
        equal(job,nil);equal(plugin.state.enabled,false)
        equal(durable.history_range,"future");equal(durable.history_start,now)
        local cutoff=now
        now=now+1000;history.callback();shown[#shown].buttons[1][1].callback()
        equal(plugin.state.history_start,cutoff)
        local before=api_calls
        plugin:onResume();step();equal(api_calls,before)
    end)
    test("current book ISBN comes from native metadata, not filtered display properties",function()
        local stats,settings,props=plugin.ui.statistics,plugin.ui.doc_settings,plugin.ui.doc_props
        plugin.ui.statistics={doc_md5="native-isbn",data={title="Exhalation",authors="Ted Chiang"}}
        plugin.ui.doc_props={title="Exhalation",authors="Ted Chiang"}
        plugin.ui.doc_settings={readSetting=function(_,key)
            if key=="doc_props" then return {identifiers="GOODREADS:41160292\nISBN:9781101947883"} end
        end}
        local _,meta=plugin:currentBook()
        equal(meta.isbn,"9781101947883")
        plugin.ui.statistics,plugin.ui.doc_settings,plugin.ui.doc_props=stats,settings,props
    end)
    test("edition warning cancels safely and explicit approval rechecks before uploading",function()
        plugin:stopSync();plugin.state.enabled=false;plugin.suspending=false;plugin.closed=nil
        local Upload=require("readwisebooks_upload")
        local inspect,put=Upload.inspect,stubs.readwisebooks_http.putFile
        Upload.inspect=function() assert(in_worker);return {file_name="warning.epub",size=12,digest="hash"} end
        stubs.readwisebooks_http.putFile=function() assert(in_worker);return true end
        plugin.ui.document={file="warning.epub"};plugin.book_key="warning-book"
        plugin.ui.doc_props={title="Will",authors="Will Smith"} -- KOReader filters identifiers from display props.
        plugin.ui.doc_settings={readSetting=function(_,key)
            if key=="doc_props" then return {identifiers="isbn:9781473569270\n9781984877932"} end
        end}
        plugin.state.maps["warning-book"]=8
        local acknowledgments=require("json").encode(plugin.state.acks)
        local lookups,creates=0,0
        request_handler=function(method,path)
            if path=="/books?ids=8" then lookups=lookups+1;return {results={{id=8,status="currently_reading",product={isbn="9781984877932"}}}} end
            if path=="/uploads" then
                creates=creates+1;return {results={{status="created",upload={id=11,upload_status="pending",expires_at="2099-01-01T00:00:00Z"},
                    upload_url="https://readwise-assets.s3.amazonaws.com/file",upload_headers={}}}}
            end
            return {results={{status="processing",upload={id=11,upload_status="ready",book={id=99}}}}}
        end
        local function drain() for _=1,8 do scheduled[#scheduled]();if job then finishRequest() end end end
        plugin:uploadCurrentEpub();drain()
        local warning=shown[#shown]
        equal(warning.ok_text,"Upload anyway");assert(warning.text:find("9781473569270",1,true))
        equal(creates,0);equal((durable.epub_uploads or {})["warning.epub"],nil)
        -- Dismissing the warning has no write; a callback cannot upload a different open book.
        plugin.ui.document.file="different.epub";warning.ok_callback();equal(job,nil);equal(creates,0)
        plugin.ui.document.file="warning.epub";plugin:uploadCurrentEpub();drain()
        shown[#shown].ok_callback();drain()
        equal(lookups,3);equal(creates,1);equal(durable.epub_uploads["warning.epub"].stage,"ready")
        equal(plugin.state.maps["warning-book"],8)
        equal(require("json").encode(plugin.state.acks),acknowledgments)
        Upload.inspect,stubs.readwisebooks_http.putFile=inspect,put
    end)
    test("manual EPUB menu uploads in background while keeping existing sync state",function()
        plugin:stopSync();plugin.state.enabled=false;plugin.suspending=false;plugin.closed=nil
        local Upload=require("readwisebooks_upload")
        local inspect,put=Upload.inspect,stubs.readwisebooks_http.putFile
        Upload.inspect=function(path)
            assert(in_worker);equal(path,"upload.epub")
            return {file_name="upload.epub",size=12,digest="hash"}
        end
        local puts=0
        stubs.readwisebooks_http.putFile=function(path,record)
            assert(in_worker);equal(job,nil);equal(path,"upload.epub");equal(record.id,10)
            puts=puts+1;return true
        end
        plugin.ui.document={file="upload.epub"};plugin.book_key="upload-book"
        plugin.ui.doc_props={title="Book"}
        plugin.ui.doc_settings={readSetting=function(_,key)
            if key=="doc_props" then return {isbn="9781984877932"} end
        end}
        plugin.state.maps["upload-book"]=8
        local acknowledgments=require("json").encode(plugin.state.acks)
        request_handler=function(method,path)
            if path=="/books?ids=8" then return {results={{id=8,status="currently_reading",product={isbn="9781984877932"}}}} end
            if path=="/uploads" then return {results={{status="created",upload={id=10,upload_status="pending",expires_at="2099-01-01T00:00:00Z"},
                upload_url="https://readwise-assets.s3.amazonaws.com/file",upload_headers={}}}} end
            if method=="GET" then return {results={{id=10,upload_status="ready",book={id=99}}}} end
            return {results={{status="processing",upload={id=10,upload_status="processing"}}}}
        end
        local menu={};plugin:addToMainMenu(menu)
        local action
        for _,item in ipairs(menu.readwisebooks.sub_item_table) do
            if item.text=="Upload current EPUB" then action=item end
        end
        assert(action,"missing EPUB menu action")
        action.callback();equal(job,nil)
        for _=1,8 do
            local callback=scheduled[#scheduled];callback()
            if job then finishRequest() end
        end
        equal(puts,1);equal(durable.epub_uploads["upload.epub"].stage,"ready")
        equal(plugin.state.maps["upload-book"],8)
        equal(require("json").encode(plugin.state.acks),acknowledgments)
        equal(plugin.state.enabled,false);assert(shown[#shown].text:find("merge",1,true))
        action.callback()
        for _=1,4 do scheduled[#scheduled]();if job then finishRequest() end end
        equal(puts,1)
        Upload.inspect,stubs.readwisebooks_http.putFile=inspect,put
    end)
    test("suspend cancels an EPUB waiting for Wi-Fi without creating an upload",function()
        plugin:stopSync();plugin.ui.document={file="offline.epub"}
        deferred_online={};online=false
        local before=api_calls
        plugin:uploadCurrentEpub();equal(#deferred_online,1)
        plugin:onSuspend();online=true
        deferred_online[1]();equal(job,nil);equal(api_calls,before)
        deferred_online=nil;plugin:onResume()
    end)
    test("deferred connection tests and EPUB uploads cannot overlap when Wi-Fi returns",function()
        plugin:stopSync();plugin.ui.document={file="offline.epub"};plugin.closed=nil
        deferred_online={};online=false
        plugin:testConnection();plugin:uploadCurrentEpub()
        equal(#deferred_online,2)
        local before=#shown
        online=true;deferred_online[1]()
        equal(#shown,before+1)
        scheduled[#scheduled]();assert(job)
        local probe=job
        deferred_online[2]();equal(job,probe)
        assert(shown[#shown].text:find("connection request",1,true))
        finishRequest();equal(job,nil)
        plugin:onSuspend();deferred_online=nil;plugin:onResume()
    end)
    test("a dismissed Wi-Fi prompt for an EPUB cannot block normal sync",function()
        plugin:stopSync();plugin.ui.document={file="offline.epub"};plugin.closed=nil
        plugin.ui.statistics=nil
        deferred_online={};online=false
        plugin:uploadCurrentEpub();equal(#deferred_online,1)
        online=true;plugin.state.enabled=false
        startLibraryRequest()
        assert(job,"an uncalled Wi-Fi callback must not reserve the sync worker")
        plugin:stopSync();deferred_online=nil
    end)
    local function positionFixture()
        plugin:stopSync()
        plugin.state.enabled=false
        plugin.closed,plugin.suspending=false,false
        plugin.state.auth_error=nil
        plugin.state.pull_position=nil
        plugin.book_key="position-book"
        plugin.state.maps[plugin.book_key]=37
        plugin.state.excluded[plugin.book_key]=nil
        plugin.state.positions=nil
        plugin.state.jumps=nil
        values.token="position-token"
        online=true
        local reader={current_page=10,number_of_pages=100}
        function reader:getLastPercent() return self.current_page/self.number_of_pages end
        plugin.ui.paging=reader
        plugin.ui.rolling=nil
        plugin.ui.document={file="position.epub"}
        plugin.ui.statistics=nil
        local events={}
        plugin.ui.handleEvent=function(_,event) events[#events+1]=event end
        request_handler=function(method,path)
            assert(method=="GET" and path=="/books?ids=37")
            return {results={{id=37,progress=.7}}}
        end
        return events
    end
    test("position checks default off and run independently of uploads for linked books",function()
        local events=positionFixture()
        local menu={};plugin:addToMainMenu(menu)
        local option
        for _,item in ipairs(menu.readwisebooks.sub_item_table) do
            if item.text=="Check Readwise reading position" then option=item end
        end
        assert(option);equal(option.checked_func(),false)
        plugin:onResume();step();equal(job,nil)
        option.callback();equal(durable.pull_position,true)
        local before=#shown
        step();assert(job);finishRequest()
        equal(#shown,before+1)
        local prompt=shown[#shown]
        assert(prompt.text:find("70.0%",1,true) and prompt.text:find("10.0%",1,true))
        step();equal(job,nil)
        prompt.cancel_callback()
        equal(#events,0);equal(durable.jumps,nil)
        plugin:onNetworkConnected();step();finishRequest()
        equal(#shown,before+1)
        option.callback();equal(option.checked_func(),false)
        plugin:onResume();step();equal(job,nil)
    end)
    test("accepted jumps survive restart and exclude skipped pages from both session payloads",function()
        local events=positionFixture()
        plugin:togglePosition();step();finishRequest()
        local start=now
        shown[#shown].ok_callback()
        equal(#events,1);equal(events[1].name,"GotoPage");equal(events[1].target,70)
        local key=plugin.book_key
        equal(durable.jumps[key][1],start)
        plugin:togglePosition()
        local restored=require("readwisebooks_sync").new(durable,{},function() error("unexpected HTTP") end,function() end)
        local used,boundaries=restored:planningInputs()
        local rows={
            {rowid=1,key="before",book=key,start_time=start-60,duration=60,page=10,total_pages=100},
            {rowid=2,key="after",book=key,start_time=start,duration=60,page=70,total_pages=100},
        }
        local history=require("readwisebooks_history")
        local manifest=history.plan(rows,used,30,boundaries)
        equal(#manifest.parts,2)
        local first=assert(history.payload(manifest.parts[1],rows,37))
        local last=assert(history.payload(manifest.parts[2],rows,37))
        equal(first.percent_at_end,.10);equal(last.percent_at_start,.69)
        equal(first.paused_seconds+last.paused_seconds,0)
        equal(restored.state.readthroughs[key],nil)
    end)
    test("scroll mode jumps backward only after approval",function()
        local events=positionFixture()
        plugin.ui.rolling=plugin.ui.paging;plugin.ui.paging=nil
        plugin.ui.rolling.number_of_pages=nil
        plugin.ui.rolling.getLastPercent=function() return .88 end
        plugin.ui.view={view_mode="scroll"}
        plugin:togglePosition();step();finishRequest()
        equal(#events,0);shown[#shown].ok_callback()
        equal(events[1].name,"GotoPercent");equal(events[1].target,70)
    end)
    test("offline, excluded and unlinked books cannot initiate position requests",function()
        positionFixture()
        online=false;plugin:togglePosition();step();equal(job,nil)
        online=true;plugin.state.excluded[plugin.book_key]=true
        plugin:onResume();step();equal(job,nil)
        plugin.state.excluded[plugin.book_key]=nil;plugin.state.maps[plugin.book_key]=nil
        plugin:onNetworkConnected();step();equal(job,nil)
    end)
    test("stale responses and prompts cannot navigate after movement, remapping or close",function()
        local events=positionFixture()
        local before=#shown
        plugin:togglePosition();step()
        plugin.ui.paging.current_page=12;finishRequest();equal(#shown,before)
        plugin:onResume();step();finishRequest()
        plugin.state.maps[plugin.book_key]=38
        shown[#shown].ok_callback();equal(#events,0)
        plugin.state.maps[plugin.book_key]=37
        plugin:onNetworkConnected();step();plugin:onCloseDocument();finishRequest()
        equal(#shown,before+1);equal(#events,0)
    end)
    test("position prompts require durable jump storage before navigation",function()
        local events=positionFixture()
        plugin:togglePosition();step();finishRequest()
        save_error=true;shown[#shown].ok_callback();save_error=false
        equal(#events,0);equal(#plugin.state.jumps[plugin.book_key],0)
        plugin:onResume();step();finishRequest()
        plugin:onSuspend();shown[#shown].ok_callback();equal(#events,0)
        plugin.state.pull_position=false
        plugin:onResume()
    end)
    test("a Readwise check runs before automatic uploads and holds them for the answer",function()
        positionFixture()
        plugin.state.enabled=true
        plugin.state.pull_position=true
        plugin.state.history_range="all";plugin.state.history_start=0
        plugin:onResume();step();finishRequest()
        assert(plugin.position_check and plugin.position_check.dialog)
        step();equal(job,nil)
        shown[#shown].cancel_callback()
        equal(plugin.position_check,nil)
        step();step()
        plugin:stopSync()
    end)
    test("missing progress, unchanged pages and failed reads never navigate",function()
        local events=positionFixture()
        local before=#shown
        plugin:togglePosition()
        for _,value in ipairs{false,.01,.99,.11,"0.4"} do
            request_handler=function() return {results={{id=37,progress=value}}} end
            plugin:onResume();step();finishRequest()
            equal(plugin.position_check,nil)
        end
        request_handler=function() return nil,"offline" end
        plugin:onResume();step();finishRequest()
        equal(plugin.position_check,nil);equal(#shown,before);equal(#events,0)
    end)
    test("native destination time corrects a jump crossing a clock tick",function()
        positionFixture()
        plugin:togglePosition();step();finishRequest()
        plugin.ui.handleEvent=function()
            plugin.ui.statistics={curr_page=70,page_stat={[70]={{now+1,0}}}}
        end
        shown[#shown].ok_callback()
        equal(durable.jumps[plugin.book_key][1],now+1)
        plugin.ui.statistics=nil
    end)
    test("opening a linked paginated EPUB checks the right ID and rounds page ends",function()
        local events=positionFixture()
        plugin.state.pull_position=true
        plugin.book_key=nil
        plugin.ui.doc_settings={readSetting=function(_,_,default) return default end}
        plugin.ui.statistics={doc_md5="resume-test",data={title="Fixture",authors="Author"}}
        local key=plugin:currentBook()
        plugin.state.maps[key]=37
        plugin.ui.rolling=plugin.ui.paging;plugin.ui.paging=nil
        plugin.ui.rolling.getLastPercent=function() return .1 end
        plugin.ui.view={view_mode="page"}
        plugin.ui.document.info={number_of_pages=300}
        request_handler=function() return {results={{id=37,progress=.6667}}} end
        plugin:onReaderReady()
        scheduled[#scheduled]();step();finishRequest()
        shown[#shown].ok_callback()
        equal(events[1].name,"GotoPage");equal(events[1].target,200)
        equal(durable.jumps[key][1],now)
        plugin.ui.statistics=nil
    end)
    test("a recovered settings backup cannot turn public posting back on",function()
        values.sync={enabled=false,public_feed_after=now}
        primary_missing=true
        local recovered=dofile("main.lua")
        recovered.ui={menu={registerToMainMenu=function() end}}
        recovered:init()
        primary_missing=false
        equal(recovered.state.public_feed_after,nil)
    end)
    os.time=old_time
    G_reader_settings=old_reader
    for name in pairs(stubs) do package.loaded[name] = saved[name] end
end
