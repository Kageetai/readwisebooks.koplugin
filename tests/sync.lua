return function(test, equal)
    local Sync = require("readwisebooks_sync")
    local H, JSON = require("readwisebooks_history"), require("json")
    local function fixture(rows, options, state)
        options = options or {}
        local created, calls, saves, saved = {}, {}, 0
        state = state or { enabled = true }
        local source = {
            listBooks = function() return rows end,
            scan = function() return rows,nil,nil,true end,
            load = function(_, refs)
                local found = {}
                for _, r in ipairs(rows) do found[r.rowid] = r end
                for _, ref in ipairs(refs) do
                    if not found[ref.id] or found[ref.id].key ~= ref.key then return nil,"Source changed" end
                end
                return found
            end,
        }
        local remote = options.remote or {}
        local function record(body,result)
            for i,item in ipairs(result and result.results or {}) do
                if type(item)=="table" and item.status=="created" and body.items[i] then
                    local p=body.items[i]
                    local copy=JSON.decode(JSON.encode(p));copy.id=item.session_id
                    remote[#remote+1]=copy;created[#created+1]=p
                end
            end
        end
        local function request(method,path,body)
            calls[#calls+1] = { method=method,path=path,body=body }
            if options.request then
                local handled,a,b,c = options.request(method,path,body,remote)
                if handled then
                    if method=="POST" and path=="/sessions" then record(body,a) end
                    return a,b,c
                end
            end
            if method == "GET" and path:find("/books",1,true) then
                return { results=options.books or {{id=8,title="Title",author="Author",status="finished"}},next=JSON.util.null }
            elseif method == "GET" then return { results=remote,next=JSON.util.null }
            elseif method == "POST" and path == "/sessions" then
                local results={}
                for _ in ipairs(body.items) do results[#results+1]={status="created",session_id=100+#created+#results} end
                record(body,{results=results})
                return {results=results}
            elseif method == "PATCH" then return {results={{status="updated",id=body.items[1].id}}}
            end
            error("unexpected "..method.." "..path)
        end
        local function persist()
            saves = saves+1
            saved = JSON.decode(JSON.encode(state))
            if options.fail_save and options.fail_save(saves) then error("disk full") end
        end
        local engine = Sync.new(state,source,request,persist,options.model)
        local function drain(manual,retry_parts)
            engine:begin(retry_parts)
            for _=1,200 do if not engine:step(manual) then return end end
            error("drain did not finish")
        end
        return engine,drain,created,calls,function() return saved end
    end
    local function row(id,start,duration,book)
        return {rowid=id,key="row"..id,book=book or "a",title="Title",authors="Author",page=id,total_pages=100,
            start_time=start or 1000,duration=duration or 20}
    end
    local function uncertainFixture(options,rows)
        rows=rows or {row(1)}
        local manifest=H.plan(rows,{},30)
        for _,part in ipairs(manifest.parts) do part.uncertain=true end
        local state={enabled=false,maps={a=8,b=8},manifests={manifest}}
        return fixture(rows,options,state)
    end
    test("the latest locally uploaded session suppresses an echoed Readwise position",function()
        local rows={row(1,1000),row(2,1020)}
        rows[2].page=75
        local state={enabled=true,maps={a=8},pull_position=true,jumps={a={1020}}}
        local _,run,created,_,saved=fixture(rows,{},state)
        run()
        equal(#created,2)
        equal(created[1].percent_at_end,.01)
        equal(created[2].percent_at_start,.74)
        equal(saved().positions.a.id,8)
        equal(saved().positions.a.seen,.75)
    end)
    test("new uploads report the detected model and leave timezone to the Readwise profile",function()
        local _,drain,created=fixture({row(1)},{model="Kobo_test"})
        drain();equal(#created,1)
        equal(created[1].device.model,"Kobo_test")
        equal(created[1].device.vendor,nil);equal(created[1].device.type,nil)
        equal(created[1].timezone,nil)
        equal(created[1].started_at,"1970-01-01T00:16:40Z")
    end)
    test("unknown or invalid device models are omitted without blocking uploads",function()
        for _,model in ipairs{false,"","   ","bad\nmodel",string.rep("x",101)} do
            local _,drain,created=fixture({row(1)},{model=model})
            drain();equal(#created,1);equal(created[1].device,nil);equal(created[1].timezone,nil)
        end
    end)
    test("new uncertain uploads retain their device across restart and device changes",function()
        local remote={}
        local _,drain,_,_,saved=fixture({row(1)},{model="Kobo_test",remote=remote,request=function(method,path,body)
            if method=="POST" and path=="/sessions" then
                local copy=JSON.decode(JSON.encode(body.items[1]));copy.id=99;remote[1]=copy
                return true,nil,"response lost"
            end
            return false
        end})
        drain()
        local e,run,created=fixture({row(1)},{model="Other Reader",remote=remote},saved())
        run();equal(#created,0);assert(e.state.acks.row1)
    end)
    test("new uncertain uploads without a detected model reconcile null device fields",function()
        local remote={}
        local _,drain,_,_,saved=fixture({row(1)},{remote=remote,request=function(method,path,body)
            if method=="POST" and path=="/sessions" then
                local copy=JSON.decode(JSON.encode(body.items[1]));copy.id=99
                copy.device={model=JSON.util.null,vendor=JSON.util.null,type=JSON.util.null};remote[1]=copy
                return true,nil,"response lost"
            end
            return false
        end})
        drain()
        local e,run,created=fixture({row(1)},{model="Test Reader",remote=remote},saved())
        run();equal(#created,0);assert(e.state.acks.row1)
    end)
    test("legacy approved retries preserve the original attribution",function()
        local e,drain,created=uncertainFixture({model="Test Reader"})
        e.state.public_feed_after=900
        drain(true,{e.state.manifests[1].parts[1]});equal(#created,1)
        equal(created[1].device.model,"Palma 2");equal(created[1].device.vendor,"ONYX")
        equal(created[1].timezone,"Europe/Berlin");equal(created[1].publish_to_feed,false)
    end)
    test("feed opt-in applies per session and keeps the cutoff second private",function()
        local rows={row(1,1000),row(2,1100),row(3,1200)}
        local state={maps={a=8},public_feed_after=1100}
        local _,run,created=fixture(rows,{},state)
        run(true)
        equal(#created,3)
        equal(created[1].publish_to_feed,false)
        equal(created[2].publish_to_feed,false)
        equal(created[3].publish_to_feed,true)
        local _,run_default,private=fixture(rows)
        run_default()
        equal(#private,3)
        for _,item in ipairs(private) do equal(item.publish_to_feed,false) end
    end)
    test("a split of a native span that began before feed opt-in stays private",function()
        local _,run,created=fixture({row(1,1000,100),row(2,1200)},{},{
            maps={a=8},public_feed_after=1020,completions={{book="a",time=1050}},
        })
        run(true)
        equal(#created,3)
        equal(created[1].publish_to_feed,false)
        equal(created[2].publish_to_feed,false)
        equal(created[3].publish_to_feed,true)
    end)
    test("retries keep private attempts private after restart and feed opt-in",function()
        for _,reject in ipairs{false,true} do
            local rows={row(1,1000)}
            local saved
            local _,run,_,_,getSaved=fixture(rows,{request=function(method,path,body)
                if method=="POST" and path=="/sessions" then
                    equal(body.items[1].publish_to_feed,false)
                    local attempted=saved().manifests[1].parts[1]
                    equal(attempted.uncertain,true)
                    equal(attempted.publish_to_feed,false)
                    if reject then return true,{results={{status="error"}}} end
                    return true,nil,"response lost"
                end
                return false
            end})
            saved=getSaved
            run()
            local state=saved()
            state.public_feed_after=900
            local restored,retry,created=fixture(rows,{},state)
            retry(true,{restored.state.manifests[1].parts[1]})
            equal(#created,1);equal(created[1].publish_to_feed,false)
        end
    end)
    test("turning off feed posting makes a pending public retry private",function()
        local rows={row(1,1000)}
        local _,run,_,_,saved=fixture(rows,{request=function(method,path,body)
            if method=="POST" and path=="/sessions" then
                equal(body.items[1].publish_to_feed,true)
                return true,nil,"response lost"
            end
            return false
        end},{maps={a=8},public_feed_after=900})
        run(true)
        local state=saved()
        equal(state.manifests[1].parts[1].publish_to_feed,true)
        state.public_feed_after=nil
        local restored,retry,created=fixture(rows,{},state)
        retry(true,{restored.state.manifests[1].parts[1]})
        equal(#created,1);equal(created[1].publish_to_feed,false)
    end)
    test("matching reading from a different device stays held",function()
        local remote={id=99,book_id=8,started_at="1970-01-01T00:16:40Z",ended_at="1970-01-01T00:17:00Z",
            paused_seconds=0,format="ebook",percent_at_start=0,percent_at_end=.01,device={model="Other Reader"}}
        local e,drain,created=fixture({row(1)},{model="Kobo_test",remote={remote}})
        drain();equal(#created,0);assert(not e.state.acks.row1)
    end)
    test("legacy uncertain uploads reconcile the old device after upgrading on another reader",function()
        local remote={id=99,book_id=8,started_at="1970-01-01T00:16:40Z",ended_at="1970-01-01T00:17:00Z",
            paused_seconds=0,format="ebook",percent_at_start=0,percent_at_end=.01,
            device={model="Palma 2",vendor="ONYX",type="Handset"}}
        local e,drain,created=uncertainFixture({model="Kobo_test",remote={remote}})
        drain(true);equal(#created,0);assert(e.state.acks.row1)
    end)
    test("contained source artifacts sync once and remain covered after restart",function()
        local outer,inner=row(1,1000,15),row(2,1010,4)
        outer.page,inner.page=4,4
        local e,drain,created=fixture({outer,inner},{},{enabled=true,maps={a=8},errors={a="Overlapping source spans need review."}})
        drain();equal(#created,1);equal(created[1].paused_seconds,0)
        equal(created[1].started_at,"1970-01-01T00:16:40Z");equal(created[1].ended_at,"1970-01-01T00:16:55Z")
        assert(e.state.acks.row1 and not e.state.acks.row2);equal(e:status({}).heading,"Caught up")
        drain();equal(#created,1)
        local restored,again,uploaded=fixture({outer,inner},{},JSON.decode(JSON.encode(e.state)))
        again();equal(#uploaded,0);equal(restored:status({}).heading,"Caught up")
        equal(inner.duration,4);equal(outer.duration,15)
    end)
    test("containment cannot rewrite an uncertain frozen session or bypass a remote overlap",function()
        local outer,inner=row(1,1000,15),row(2,1010,4)
        outer.page,inner.page=4,4
        local manifest=H.plan({inner},{},30);manifest.parts[1].uncertain=true
        local payload=assert(H.payload(manifest.parts[1],{[2]=inner},8,"Europe/Berlin"))
        local frozen,drain,created=fixture({outer,inner},{},{enabled=true,maps={a=8},manifests={manifest}})
        drain();equal(#created,0);assert(manifest.parts[1].uncertain)
        equal(manifest.parts[1].start,1010);equal(manifest.parts[1].refs[1].id,2)
        equal(frozen:status({}).heading,"Needs attention")
        payload.id=99
        outer.context,inner.context=nil,nil
        local e,check,uploaded=fixture({outer,inner},{remote={payload}},{enabled=true,maps={a=8},acks={row2=true}})
        check();equal(#uploaded,0);assert(not e.state.acks.row1)
        equal(e:status({}).heading,"Needs attention")
    end)
    test("same-start artifacts bypass source-change holds only for the confirmed containing fingerprint",function()
        for _,prior in ipairs{"row1","changed-old-row"} do
            local outer,inner=row(1,1000,15),row(2,1000,4)
            outer.page,inner.page=4,4;outer.source_key,inner.source_key="same","same"
            local e,drain,created=fixture({outer,inner},{},{enabled=true,maps={a=8},acks={row1=true},ack_sources={same=prior}})
            drain();equal(#created,0);assert(not e.state.acks.row2)
            if prior=="row1" then equal(e:status({}).heading,"Caught up")
            else assert(e.state.errors.a:find("changed",1,true));equal(e:status({}).heading,"Needs attention") end
        end
    end)
    test("history choices save a fixed cutoff and selecting the same mode does not move it",function()
        local e=fixture({})
        e:setHistoryRange("future",40000000);equal(e.state.history_start,40000000)
        e:setHistoryRange("future",50000000);equal(e.state.history_start,40000000)
        e:setHistoryRange("30days",40000000);equal(e.state.history_start,37408000)
        e:setHistoryRange("365days",40000000);equal(e.state.history_start,8464000)
        e:setHistoryRange("all",40000000);equal(e.state.history_start,0)
        assert(not pcall(e.setHistoryRange,e,"invalid",40000000))
        equal(e.state.history_range,"all")
    end)
    test("history estimates paginate and count only locally pending reading within each cutoff",function()
        local old,acknowledged=row(1,1000),row(2,2000)
        local first,second,excluded=row(3,3000),row(4,3025),row(5,4000,20,"b")
        local frozen=row(6,5000)
        local manifest=H.plan({frozen},{},30)
        local state={acks={row2=true},excluded={b=true},manifests={manifest},
            completions={{book="a",time=3022}},history_range="future",history_start=3000}
        local engine,_,_,calls,saved=fixture({},{},state)
        local source={scan=function(_,cursor)
            if not cursor then return {old,acknowledged},nil,"next",false end
            equal(cursor,"next")
            return {first,second,excluded,frozen},nil,nil,true
        end}
        local now=6000
        local estimate=engine:historyEstimator(source,{all=0,future=engine:historyStart("future",now),narrow=4000},now)
        equal(estimate(),false)
        local counts=estimate()
        equal(counts.all,4)
        equal(counts.future,3)
        equal(counts.narrow,1)
        equal(#calls,0)
        equal(saved(),nil)
        equal(engine.cursor,nil)
    end)
    test("history cutoff skips old source errors, creation and completion but includes its exact boundary",function()
        local a,b=row(1,1000,2000),row(2,2000,20,"b")
        a.title,a.authors="Old manual","N/A"
        local e,drain,created,calls=fixture({a,b},{},{enabled=true,maps={b=8}})
        e:complete("a",1500);e:complete("b",2500)
        e:setHistoryRange("future",2000)
        drain();equal(#created,1);equal(created[1].started_at,"1970-01-01T00:33:20Z")
        assert(not e.state.acks.row1 and e.state.acks.row2)
        assert(not e.state.completions[1].done and e.state.completions[2].done)
        equal(e:status({}).heading,"Caught up");equal(#e:status({}).held,0)
        for _,call in ipairs(calls) do assert(not (call.method=="POST" and call.path=="/books")) end
    end)
    test("narrowing history keeps frozen uncertainty and widening never resends confirmed reading",function()
        local rows={row(1,1000),row(2,3000)}
        local manifest=H.plan(rows,{},30);manifest.parts[1].uncertain=true
        local e,drain,created,_,saved=fixture(rows,{},{enabled=true,maps={a=8},manifests={manifest}})
        e:setHistoryRange("future",2000)
        drain();equal(#created,1);assert(e.state.acks.row2 and not e.state.acks.row1)
        local old=manifest.parts[1];assert(old.uncertain and not old.id)
        equal(e:status({}).heading,"Caught up")
        local restored,run,new=fixture(rows,{},saved())
        equal(restored.state.history_start,2000)
        restored:setHistoryRange("all",4000)
        run();equal(#new,0);assert(old.uncertain)
        local pending=restored.state.manifests[1].parts[1]
        run(true,{pending});equal(#new,1);assert(restored.state.acks.row1 and restored.state.acks.row2)
    end)
    test("cutoff skips a crossing frozen part without clipping its saved boundaries",function()
        local rows={row(1,1000),row(2,1025)}
        local manifest=H.plan(rows,{},30);local original=JSON.encode(manifest)
        local e,drain,created=fixture(rows,{},{enabled=true,maps={a=8},manifests={manifest}})
        e:setHistoryRange("future",1020);drain()
        equal(#created,0);equal(JSON.encode(manifest),original)
        assert(not e.state.acks.row1 and not e.state.acks.row2)
        equal(e:status({}).heading,"Caught up")
    end)
    test("future-only cutoff survives restart and includes later offline reading",function()
        local rows={row(1,1000),row(2,2000)}
        local e,drain,created,_,saved=fixture(rows,{},{enabled=false,maps={a=8}})
        e:setHistoryRange("future",2000);drain(true)
        equal(#created,1)
        rows[#rows+1]=row(3,4000)
        local restored,run,new=fixture(rows,{},saved())
        run(true);equal(#new,1)
        equal(new[1].started_at,"1970-01-01T01:06:40Z")
        equal(restored.state.history_start,2000);equal(restored.state.enabled,false)
        assert(not restored.state.acks.row1 and restored.state.acks.row2 and restored.state.acks.row3)
    end)
    test("old uncertain book creation is hidden until the selected range contains reading for it",function()
        for _,start in ipairs{1000,2000} do
            local e,drain,created=fixture({row(1,start)},{books={}},{enabled=true,creates={a=true}})
            e:setHistoryRange("future",2000);drain();equal(#created,0)
            if start<2000 then equal(e:status({}).heading,"Caught up")
            else equal(e:status({}).heading,"Needs attention");assert(e.state.creates.a) end
        end
    end)
    test("widening history cannot overwrite a newer confirmed completion",function()
        local e,drain,_,calls=fixture({},{},{enabled=true,maps={a=8},
            completions={{book="a",time=1000},{book="a",time=3000,done=true}}})
        e:setHistoryRange("future",2000);drain()
        e:setHistoryRange("all",4000);drain()
        for _,call in ipairs(calls) do assert(call.method~="PATCH") end
        assert(e.state.completions[1].done)
    end)
    test("widening history cannot mark an already-synced reread finished",function()
        local e,drain,_,calls=fixture({row(1,3000)},{},{enabled=true,maps={a=8},
            completions={{book="a",time=1000}},readthroughs={a={{start=2500,explicit=true}}}})
        e:setHistoryRange("future",2000);drain()
        local before=#calls
        e:setHistoryRange("all",4000);drain()
        for n=before+1,#calls do assert(calls[n].method~="PATCH") end
        assert(e.state.completions[1].done)
    end)
    test("older completion checks remote reread history when its local confirmation marker is missing",function()
        local e,drain,_,calls=fixture({},
            {books={{id=8,status="currently_reading"}},remote={{id=99,book_id=8,started_at="1970-01-01T00:50:00Z"}}},
            {enabled=true,maps={a=8},completions={{book="a",time=1000}},readthroughs={a={{start=2500,explicit=true}}}})
        e:setHistoryRange("all",4000);drain()
        for _,call in ipairs(calls) do assert(call.method~="PATCH") end
        assert(e.state.completions[1].done)
    end)
    test("older completion stays held when newer remote reading cannot be checked",function()
        local e,drain,_,calls=fixture({}, {request=function(method,path)
            if method=="GET" and path:find("/sessions",1,true) then return true,nil,"Offline" end
        end}, {enabled=true,maps={a=8},completions={{book="a",time=1000}},
            readthroughs={a={{start=2500,explicit=true}}}})
        e:setHistoryRange("all",4000);drain()
        for _,call in ipairs(calls) do assert(call.method~="PATCH") end
        assert(not e.state.completions[1].done);equal(e.state.errors.a,"Offline")
    end)
    test("session batches cap at ten with durable uncertainty and bounded full-state saves",function()
        local rows={};for n=1,25 do rows[n]=row(n,1000+(n-1)*60) end
        local durable,saves,sizes=nil,0,{}
        local e,drain,created=fixture(rows,{request=function(method,path,body)
            if method=="POST" and path=="/sessions" then
                sizes[#sizes+1]=#body.items
                local uncertain=0
                for _,part in ipairs(durable.manifests[1].parts) do if part.uncertain and not part.id then uncertain=uncertain+1 end end
                equal(uncertain,#body.items)
            end
            return false
        end},{enabled=true,maps={a=8}})
        e.persist=function() saves=saves+1;durable=JSON.decode(JSON.encode(e.state)) end
        drain()
        equal(#sizes,3);equal(sizes[1],10);equal(sizes[2],10);equal(sizes[3],5)
        equal(#created,25);assert(saves<=11,"full-state saves should be bounded per batch")
        for n=1,25 do assert(durable.acks["row"..n]) end
    end)
    test("excluded books skip creation, sessions and completion without blocking other books",function()
        local a,b=row(1),row(2,1100,20,"b")
        a.title,a.authors="KOReader Quickstart Guide","N/A"
        b.title="Other"
        local e,drain,created,calls=fixture({a,b},{books={{id=8,title="Other",author="Author",status="finished"}}},
            {enabled=true,excluded={a=true},creates={a=true}})
        e:complete("a",2000)
        drain();equal(#created,1);assert(e.state.acks.row2 and not e.state.acks.row1)
        assert(not e.state.completions[1].done)
        local status=e:status({})
        equal(status.heading,"Caught up");equal(#status.held,0);equal(status.excluded,1)
        for _,call in ipairs(calls) do assert(call.method~="PATCH" and not (call.method=="POST" and call.path=="/books")) end
        e:reading("a",3000);e:complete("a",4000)
        equal(e:status({}).heading,"Caught up")
    end)
    test("exclusion persists and retains frozen uncertainty for safe re-inclusion",function()
        local e,drain,created,_,saved=uncertainFixture()
        e:setExcluded("a",true)
        drain(true);equal(#created,0)
        local restored,run,new=fixture({row(1)},{},saved())
        run(true);equal(#new,0);assert(restored.state.excluded.a)
        local part=restored.state.manifests[1].parts[1]
        assert(part.uncertain and not restored.state.acks.row1)
        restored:setExcluded("a",false)
        run(true);equal(#new,0)
        run(true,{part});equal(#new,1);assert(restored.state.acks.row1)
    end)
    test("mixed batch results preserve successes and retry only rejected items after restart",function()
        local rows={row(1,1000),row(2,1100),row(3,1200)}
        local remote={}
        local e,drain,created,_,saved=fixture(rows,{remote=remote,request=function(method,path,body)
            if method=="POST" and path=="/sessions" and #body.items==3 then
                return true,{results={{status="created",session_id=501},{status="error"},{status="created",session_id=503}}}
            end
            return false
        end})
        drain();equal(#created,2)
        assert(e.state.acks.row1 and not e.state.acks.row2 and e.state.acks.row3)
        local restored,run,new=fixture(rows,{remote=remote},saved())
        run();equal(#new,1);equal(new[1].started_at,"1970-01-01T00:18:20Z")
        assert(restored.state.acks.row1 and restored.state.acks.row2 and restored.state.acks.row3)
    end)
    test("lost batch responses reconcile received items and hold missing items without replay",function()
        local rows={row(1,1000),row(2,1100),row(3,1200)}
        local remote={}
        local _,drain,_,_,saved=fixture(rows,{remote=remote,request=function(method,path,body)
            if method=="POST" and path=="/sessions" then
                equal(#body.items,3)
                for n=1,2 do local p=JSON.decode(JSON.encode(body.items[n]));p.id=600+n;remote[#remote+1]=p end
                return true,nil,"response lost"
            end
            return false
        end})
        drain()
        local e,run,new=fixture(rows,{remote=remote},saved())
        run();equal(#new,0)
        assert(e.state.acks.row1 and e.state.acks.row2 and not e.state.acks.row3)
        local missing=e.state.manifests[1].parts[3]
        assert(missing.uncertain)
        run(true,{missing});equal(#new,1);assert(e.state.acks.row3)
    end)
    test("a truncated batch result leaves every unmatched outcome uncertain",function()
        local rows={row(1,1000),row(2,1100)}
        local remote={}
        local e,drain,_,_,saved=fixture(rows,{remote=remote,request=function(method,path)
            if method=="POST" and path=="/sessions" then return true,{results={{status="created",session_id=701}}} end
            return false
        end})
        drain();assert(not e.state.acks.row1 and not e.state.acks.row2)
        for _,part in ipairs(e.state.manifests[1].parts) do assert(part.uncertain) end
        local restored,run,new=fixture(rows,{remote=remote},saved())
        run();equal(#new,0);assert(restored.state.acks.row1 and not restored.state.acks.row2)
    end)
    test("batches preserve intervening-manifest chronology",function()
        local rows={row(1,1000),row(2,2000),row(3,3000)}
        local state={enabled=true,maps={a=8},manifests={(H.plan({rows[1],rows[3]},{},30)),(H.plan({rows[2]},{},30))}}
        local _,drain,created=fixture(rows,{},state)
        drain();equal(#created,3)
        equal(created[1].started_at,"1970-01-01T00:16:40Z")
        equal(created[2].started_at,"1970-01-01T00:33:20Z")
        equal(created[3].started_at,"1970-01-01T00:50:00Z")
    end)
    test("new reading promotes shelves by default and toggle off still uploads manually",function()
        for _,mode in ipairs{"default",true,false} do
            local state={enabled=false,maps={a=8}}
            if mode~="default" then state.auto_reading_status=mode end
            local e,drain,created,calls=fixture({row(1)},{books={{id=8,title="Title",author="Author",status="want_to_read"}}},state)
            e:reading("a",900);drain(true)
            equal(#created,1);equal(e.state.enabled,false)
            local updates=0
            for _,call in ipairs(calls) do
                if call.method=="PATCH" then
                    updates=updates+1;equal(call.body.items[1].status,"currently_reading")
                    equal(call.body.items[1].started_reading_at,"1970-01-01T00:15:00Z")
                end
            end
            equal(updates,mode==false and 0 or 1)
        end
    end)
    test("newly created books move from the default shelf only when reading status is enabled",function()
        for _,enabled in ipairs{true,false} do
            local options={books={}}
            options.request=function(method,path)
                if method=="POST" and path=="/books" then
                    options.books={{id=8,title="Title",author="Author",status="want_to_read"}}
                    return true,{results={{status="created",book_id=8}}}
                end
                return false
            end
            local e,drain,created,calls=fixture({row(1)},options,{enabled=true,auto_reading_status=enabled})
            e:reading("a",900);drain();equal(#created,1);equal(e.state.maps.a,8)
            local updates=0
            for _,call in ipairs(calls) do if call.method=="PATCH" then updates=updates+1 end end
            equal(updates,enabled and 1 or 0)
        end
    end)
    test("disabled reading status allows sessions and preserves explicit completion updates",function()
        local e,drain,created,calls=fixture({row(1)},{},{enabled=true,maps={a=8},auto_reading_status=false})
        e:reading("a",900);e:reread("a",950);drain();equal(#created,1)
        e:complete("a",2000);drain()
        equal(#created,1)
        local finished=0
        for _,call in ipairs(calls) do
            if call.method=="PATCH" then equal(call.body.items[1].status,"finished");finished=finished+1 end
        end
        equal(finished,1)
    end)
    test("enabling reading status applies to later uploads and preserves an existing start date",function()
        local rows={row(1)}
        local e,drain,created,calls=fixture(rows,{books={{id=8,status="want_to_read",started_reading_at="1969-12-31T12:00:00Z"}}},
            {enabled=true,maps={a=8},auto_reading_status=false})
        e:reading("a",900);drain();equal(#created,1)
        e.state.auto_reading_status=true;rows[#rows+1]=row(2,1100)
        drain();equal(#created,2)
        local updates=0
        for _,call in ipairs(calls) do
            if call.method=="PATCH" then updates=updates+1;equal(call.body.items[1].started_reading_at,nil) end
        end
        equal(updates,1)
    end)
    test("finished status defaults on and disabling it keeps completion local without holding manual uploads",function()
        for _,mode in ipairs{"default",true,false} do
            local state={enabled=false,maps={a=8}}
            if mode~="default" then state.auto_finished_status=mode end
            local e,drain,created,calls=fixture({row(1)},{books={{id=8,status="currently_reading"}}},state)
            e:reading("a",900);e:complete("a",2000);drain(true)
            equal(#created,1);equal(e.state.enabled,false)
            local updates=0
            for _,call in ipairs(calls) do
                if call.method=="PATCH" then
                    updates=updates+1;equal(call.body.items[1].status,"finished")
                    equal(call.body.items[1].finished_reading_at,"1970-01-01T00:33:20Z")
                end
            end
            equal(updates,mode==false and 0 or 1)
            if mode==false then assert(not e.state.completions[1].done) else assert(e.state.completions[1].done) end
            equal(e:status({}).heading,"Caught up")
        end
    end)
    test("disabled completion-only events do not create books or close-book holds",function()
        local e,drain,created,calls=fixture({},{},{enabled=true,auto_finished_status=false})
        e:complete("a",2000,true);drain()
        equal(#created,0);equal(e:status({}).heading,"Caught up");equal(#e:status({}).held,0)
        for _,call in ipairs(calls) do equal(call.method,"GET") end
        assert(not e.state.completions[1].done and e.state.completions[1].wait_for_close)
    end)
    test("saved completions survive disabled uploads and sync once after re-enabling",function()
        local e,drain=fixture({},{},{enabled=true,maps={a=8},auto_finished_status=false})
        e:complete("a",2000);drain()
        assert(not e.state.completions[1].done)
        local restored,again,_,calls=fixture({},{},JSON.decode(JSON.encode(e.state)))
        again();equal(restored:status({}).heading,"Caught up")
        restored.state.auto_finished_status=true;again();again()
        local finished=0
        for _,call in ipairs(calls) do if call.method=="PATCH" then finished=finished+1;equal(call.body.items[1].finished_reading_at,"1970-01-01T00:33:20Z") end end
        equal(finished,1);assert(restored.state.completions[1].done)
    end)
    test("disabled completions do not block later reread sessions or overwrite them when re-enabled",function()
        local rows={row(1,3000)}
        local e,drain,created,calls=fixture(rows,{books={{id=8,status="currently_reading",started_reading_at="1970-01-01T00:41:40Z"}}},
            {enabled=true,maps={a=8},auto_finished_status=false,completions={{book="a",time=1000}},readthroughs={a={{start=2500,explicit=true}}}})
        drain();equal(#created,1);equal(e:status({}).heading,"Caught up")
        local before=#calls;e.state.auto_finished_status=true;drain()
        for n=before+1,#calls do assert(calls[n].method~="PATCH") end
        assert(e.state.completions[1].done)
    end)
    test("batches stop at completion and reread boundaries without repeated shelf writes",function()
        local e,drain,_,calls=fixture({row(1,1000),row(2,3000),row(3,3100)})
        e:reading("a",900);e:complete("a",2000);e:reread("a",2500)
        drain()
        local sizes,reading,finished,second={},0
        for index,call in ipairs(calls) do
            if call.method=="PATCH" and call.body.items[1].status=="currently_reading" then reading=reading+1 end
            if call.method=="PATCH" and call.body.items[1].status=="finished" then finished=index end
            if call.method=="POST" and call.path=="/sessions" then sizes[#sizes+1]=#call.body.items;if #sizes==2 then second=index end end
        end
        equal(#sizes,2);equal(sizes[1],1);equal(sizes[2],2)
        equal(reading,1);assert(finished<second)
    end)
    test("explicit retry checks fresh sessions and resends a missing upload once",function()
        local e,drain,created,calls=uncertainFixture()
        local part=e.state.manifests[1].parts[1]
        drain(true);equal(#created,0)
        e.sessions[8]={done=true,items={}}
        local before=#calls
        drain(true,{part});equal(#created,1)
        equal(calls[before+1].method,"GET");assert(calls[before+2].path:find("/sessions",1,true))
        assert(e.state.acks.row1);equal(e.state.enabled,false)
        drain(true);equal(#created,1)
    end)
    test("retry approval covers only selected parts and is lost after an uncertain response",function()
        local attempts=0
        local options={request=function(method)
            if method=="POST" then attempts=attempts+1;return true,nil,"response lost" end
            return false
        end}
        local rows={row(1),row(2,1100,20,"b")}
        local e,drain,_,_,saved=uncertainFixture(options,rows)
        local part=e.state.manifests[1].parts[1]
        drain(true,{part});equal(attempts,1)
        drain(true);equal(attempts,1)
        assert(part.uncertain and not e.state.acks.row1 and not e.state.acks.row2)
        local _,run=fixture(rows,options,saved())
        run(true);equal(attempts,1)
    end)
    test("approved retries still reconcile matches and reject overlaps or failed lookups",function()
        local exact={id=99,book_id=8,started_at="1970-01-01T00:16:40Z",ended_at="1970-01-01T00:17:00Z",
            paused_seconds=0,format="ebook",percent_at_start=0,percent_at_end=.01,
            device={model="Palma 2",vendor="ONYX",type="Handset"}}
        local overlap=JSON.decode(JSON.encode(exact));overlap.percent_at_end=.02
        for _,options in ipairs({{remote={exact}},{remote={exact,exact}},{remote={overlap}},
            {request=function(method,path) if method=="GET" and path:find("/sessions",1,true) then return true,nil,"offline" end;return false end}}) do
            local e,drain,created=uncertainFixture(options)
            local part=e.state.manifests[1].parts[1]
            drain(true,{part});equal(#created,0)
            if options.remote and #options.remote==1 and options.remote[1]==exact then assert(e.state.acks.row1)
            else assert(part.uncertain and not e.state.acks.row1) end
        end
    end)
    test("approved retries wait for every session page before deciding to resend",function()
        local lookups=0
        local e,drain,created=uncertainFixture({request=function(method,path)
            if method=="GET" and path:find("/sessions",1,true) then
                lookups=lookups+1
                if lookups==1 then return true,{results={},next="/sessions?cursor=next"} end
                return true,nil,"second page failed"
            end
            return false
        end})
        drain(true,{e.state.manifests[1].parts[1]})
        equal(lookups,2);equal(#created,0)
    end)
    test("controlled retry persists uncertainty before any remote write",function()
        local e,_,created,calls=uncertainFixture()
        local part=e.state.manifests[1].parts[1]
        e:begin({part})
        e.persist=function() error("disk full") end
        local failed=false
        for _=1,20 do if not pcall(e.step,e,true) then failed=true;break end end
        assert(failed and part.uncertain)
        equal(#created,0)
        for _,call in ipairs(calls) do equal(call.method,"GET") end
    end)
    test("historical books link globally, upload, and never downgrade finished shelves", function()
        local e,drain,created,calls = fixture({row(1),row(2,1100,20,"b")})
        drain()
        equal(#created,2)
        assert(e.state.acks.row1 and e.state.acks.row2)
        for _, c in ipairs(calls) do assert(c.method~="PATCH") end
        drain(); equal(#created,2)
    end)
    test("checking acknowledged history skips overlap planning, requests and settings writes",function()
        local rows={row(1),row(2,1100)}
        local e,drain,created,calls=fixture(rows)
        drain()
        local saves=0
        e.persist=function() saves=saves+1 end
        local requests=#calls
        local covered,plan=H.covered,H.plan
        local function unexpectedPlanning() error("acknowledged rows reached overlap planning") end
        H.covered,H.plan=unexpectedPlanning,unexpectedPlanning
        local ok,err=pcall(drain)
        H.covered,H.plan=covered,plan
        assert(ok,err)
        equal(saves,0)
        equal(#created,2)
        equal(#calls,requests)
        assert(e.check_complete and e.state.acks.row1 and e.state.acks.row2)
        assert(e.in_range.a)
    end)
    test("pending reading checks every library page before matching a book",function()
        local _,drain,created,calls=fixture({row(1)},{request=function(method,path)
            if method=="GET" and path=="/books?limit=500" then
                return true,{results={},next="/books?cursor=next"}
            end
        end})
        drain()
        equal(#created,1)
        equal(calls[2].path,"/books?cursor=next")
        for _,call in ipairs(calls) do assert(call.method~="POST" or call.path=="/sessions") end
    end)
    test("paused sync sends nothing and resumes old and late-flushed rows", function()
        local rows={row(1)}
        local e,drain,created,calls = fixture(rows)
        e.state.enabled=false; drain(); equal(#calls,0)
        rows[#rows+1]=row(2,1100)
        e.state.enabled=true; drain(); equal(#created,2)
    end)
    test("manual run uploads while automatic sync stays off",function()
        local e,drain,created,calls=fixture({row(1)},{},{enabled=false})
        e:reading("a",900);e:complete("a",2000)
        equal(e.state.readthroughs.a[1].start,900)
        drain();equal(#calls,0)
        drain(true);equal(#created,1)
        equal(e.state.enabled,false)
        assert(e.state.completions[1].done)
        local count=#calls
        drain();equal(#calls,count)
    end)
    test("previously held backward reading uploads once and releases completion",function()
        local rows={row(1,1000),row(2,1025),row(3,1050)}
        rows[1].page,rows[2].page,rows[3].page=10,8,9
        local state={enabled=true,acks={row1=true},maps={a=8},
            errors={a="Backwards navigation needs API validation; source retained."}}
        local remote={}
        local e,drain,created,_,saved=fixture(rows,{remote=remote},state)
        e:complete("a",2000)
        drain()
        equal(#created,1)
        equal(created[1].percent_at_start,.07);equal(created[1].percent_at_end,.09)
        equal(created[1].paused_seconds,5)
        assert(e.state.acks.row1 and e.state.acks.row2 and e.state.acks.row3)
        equal(e.state.errors.a,nil);assert(e.state.completions[1].done)
        drain();equal(#created,1)
        local restored,run,new=fixture(rows,{remote=remote},saved())
        run();equal(#new,0)
        assert(restored.state.acks.row2 and restored.state.acks.row3)
    end)
    test("split row retains first success across failure and restart", function()
        local start=os.time{year=2026,month=11,day=1,hour=23,min=59,sec=50}
        local options={request=function(method,path,body)
            if method=="POST" and path=="/sessions" and #body.items==2 then
                return true,{results={{status="created",session_id=99},{status="error"}}}
            end
            if method=="POST" and body.items[1].started_at==os.date("!%Y-%m-%dT%H:%M:%SZ",start+10) then
                return true,nil,"validation",400
            end
            return false
        end}
        local rows={row(1,start,20)}
        local e,drain,created,_,saved=fixture(rows,options)
        drain(); equal(#created,1); equal(e.state.acks.row1,nil)
        local again,run,new=fixture(rows,{},saved())
        run(); equal(#new,1); assert(again.state.acks.row1)
    end)
    test("lost response reconciles created session after restart without another POST", function()
        local remote={}
        local rows={row(1)}
        local options={remote=remote,request=function(method,path,body)
            if method=="POST" then
                local p=require("json").decode(require("json").encode(body.items[1]));p.id=99;remote[#remote+1]=p
                return true,nil,"response lost"
            end
            return false
        end}
        local _,drain,_,_,saved=fixture(rows,options);drain()
        local e,run,created=fixture(rows,{remote=remote},saved());run()
        equal(#created,0);assert(e.state.acks.row1)
    end)
    test("ambiguous sessions and failed lookups never trigger creates", function()
        local rows={row(1)}
        local p=assert(H.payload(H.plan(rows,{},30).parts[1],{[1]=rows[1]},8))
        p.id=1
        local _,drain,created=fixture(rows,{remote={p,p}});drain();equal(#created,0)
        local _,run,new=fixture(rows,{request=function(method,path)
            if method=="GET" and path:find("sessions") then return true,nil,"offline" end
            return false
        end});run();equal(#new,0)
    end)
    test("an ambiguous book does not block a different book", function()
        local a,b=row(1),row(2,1100,20,"b");b.title="Other"
        local e,drain,created=fixture({a,b},{books={{id=1,title="Title",author="Author"},{id=2,title="Title",author="Author"},{id=3,title="Other",author="Author"}}})
        drain();equal(#created,1);assert(e.choices.a)
    end)
    test("completion remains queued during pause and follows earlier sessions", function()
        local e,drain,_,calls=fixture({row(1)})
        e:complete("a",2000)
        e.state.enabled=false;drain();equal(#calls,0)
        e.state.enabled=true;drain()
        equal(calls[#calls].method,"PATCH")
        equal(calls[#calls].body.items[1].status,"finished")
        assert(e.state.completions[1].done)
    end)
    test("uncertain book creation is reconciled rather than blindly repeated", function()
        local rows={row(1)}
        local _,drain,_,_,saved=fixture(rows,{books={},request=function(method)
            if method=="POST" then return true,nil,"lost response" end
            return false
        end});drain()
        local e,run,created,calls=fixture(rows,{books={}},saved());run()
        equal(#created,0)
        for _, c in ipairs(calls) do assert(c.method~="POST") end
        assert(e.state.creates.a)
    end)
    test("explicit reread and completion apply in chronological order", function()
        local rows={row(1,1000),row(2,3000)}
        local e,drain,_,calls=fixture(rows)
        e:reading("a",900);e:complete("a",2000);e:reread("a",2500)
        drain()
        local shelves={}
        for _,call in ipairs(calls) do
            if call.method=="PATCH" then shelves[#shelves+1]=call.body.items[1].status end
        end
        equal(shelves[#shelves],"currently_reading")
    end)
    test("a persistence failure before create prevents the network write", function()
        local rows={row(1)}
        local e,_,created=fixture(rows)
        e:begin()
        for _=1,20 do
            e.persist=function()
                for _,m in ipairs(e.state.manifests) do for _,p in ipairs(m.parts) do
                    if p.uncertain then error("disk full") end
                end end
            end
            local ok=pcall(e.step,e)
            if not ok then break end
        end
        equal(#created,0)
    end)
    test("changed acknowledged source data is retained even if remote history was removed",function()
        local rows={row(1)};rows[1].source_key="source-identity"
        local _,drain,_,_,saved=fixture(rows);drain()
        rows[1].key="changed-row";rows[1].duration=21
        local e,run,created=fixture(rows,{},saved());run()
        equal(#created,0)
        assert(e.state.errors.a:find("changed"))
    end)
    test("crash before final source acknowledgement recovers confirmed session IDs",function()
        local e,_,created=fixture({row(1)})
        local durable
        e.persist=function()
            if e.state.acks.row1 then error("crash before row acknowledgement") end
            durable=JSON.decode(JSON.encode(e.state))
        end
        e:begin()
        for _=1,100 do if not pcall(e.step,e) then break end end
        equal(#created,1)
        assert(durable and not durable.acks.row1)
        local restored,drain,new=fixture({row(1)},{},durable)
        drain();equal(#new,0);assert(restored.state.acks.row1)
    end)
    test("an uncertain midnight batch item reconciles independently",function()
        local start=os.time{year=2026,month=11,day=1,hour=23,min=59,sec=50}
        local rows,remote={row(1,start,20)},{}
        local _,drain,created,_,saved=fixture(rows,{remote=remote,request=function(method,path,body)
            if method=="POST" and path=="/sessions" and #body.items==2 then
                local p=JSON.decode(JSON.encode(body.items[2]));p.id=99;remote[#remote+1]=p
                return true,{results={{status="created",session_id=98},JSON.util.null}}
            end
            if method=="POST" and path=="/sessions" and body.items[1].started_at==os.date("!%Y-%m-%dT%H:%M:%SZ",start+10) then
                local p=JSON.decode(JSON.encode(body.items[1]));p.id=99;remote[#remote+1]=p
                return true,nil,"lost second response"
            end
            return false
        end})
        drain();equal(#created,1)
        local restored,run,new=fixture(rows,{remote=remote},saved());run()
        equal(#new,0);assert(restored.state.acks.row1)
    end)
    test("authentication failures stop uploads until credentials are replaced",function()
        local e,drain,created,calls=fixture({row(1)},{request=function() return true,nil,"Authentication failed",401 end})
        drain();assert(e.state.auth_error);equal(#created,0);equal(#calls,1)
        drain();equal(#calls,1)
        drain(true);equal(#calls,1)
    end)
    test("completion waits for native close to flush its active page",function()
        local e,drain,_,calls=fixture({row(1)})
        e:complete("a",2000,true)
        drain()
        for _,c in ipairs(calls) do assert(c.method~="PATCH") end
        assert(not e.state.completions[1].done)
        e.state.completions[1].wait_for_close=nil
        drain();equal(calls[#calls].method,"PATCH")
    end)
    test("valid ISBN-10 matches ISBN-13 before title and author",function()
        local e,drain=fixture({row(1)},{books={{id=8,title="Different edition title",author="Different author",product={isbn="9780141439549"}}}})
        e.state.meta.a={title="Title",authors="Author",isbn="0141439548"}
        drain();equal(e.state.maps.a,8)
    end)
    test("likely editions wait for a choice and reuse the chosen owned ebook",function()
        local native=row(1);native.title="I Have No Mouth & I Must Scream: Stories";native.authors="Harlan Ellison"
        local books={
            {id=8870437,title="I Have No Mouth and I Must Scream",author="Harlan Ellison",creation_origin="uploaded_ebook",status="currently_reading"},
            {id=8,title="I Have No Mouth and I Must Scream",author="Harlan Ellison",creation_origin="api",status="want_to_read"},
        }
        local e,drain,created,calls=fixture({native},{books=books})
        drain();assert(e.choices.a);equal(#e.choices.a.candidates,2);equal(e.state.maps.a,nil);equal(#created,0)
        for _,call in ipairs(calls) do equal(call.method,"GET") end
        e:choose("a",8870437);native.context=nil;drain();equal(e.state.maps.a,8870437);equal(#created,1);equal(created[1].book_id,8870437)
        for _,call in ipairs(calls) do assert(call.path~="/books" or call.method~="POST") end
    end)
    test("one normalized title or subtitle match still requires a choice",function()
        for _,titles in ipairs{{"A BOOK!","a book"},{"A Book: Stories","A Book"},{"A Book","A Book: Stories"},{"A & B","A and B"}} do
            local native=row(1);native.title=titles[1]
            local e,drain,created,calls=fixture({native},{books={{id=8,title=titles[2],author="AUTHOR"}}})
            drain();assert(e.choices.a);equal(#e.choices.a.candidates,1);equal(e.state.maps.a,nil);equal(#created,0)
            for _,call in ipairs(calls) do equal(call.method,"GET") end
        end
    end)
    test("likely titles require a known matching author and retain distinct subtitles",function()
        for _,case in ipairs{{"A Book","A Book: Stories","Other"},{"A Book","A Book: Stories",""},{"A Book","A Book: Stories","n/a"},{"A Book: One","A Book: Two","Author"},{"A Book","A Different Book","Author"},{"A Book","A Book Deluxe Edition","Author"}} do
            local native=row(1);native.title=case[1]
            local posts=0
            local e,drain=fixture({native},{books={{id=8,title=case[2],author=case[3]}},request=function(method,path)
                if method=="POST" and path=="/books" then posts=posts+1;return true,{results={{status="created",book_id=8}}} end
                return false
            end})
            drain();equal(e.choices.a,nil);equal(posts,1)
        end
    end)
    test("likely matches ignore deleted books and preserve uncertain creation holds",function()
        local native=row(1);native.title="A Book: Stories"
        local e,drain,created,calls=fixture({native},{books={{id=8,title="A Book",author="Author",status="deleted"}}},{enabled=true,creates={a=true}})
        drain();equal(e.choices.a,nil);assert(e.state.creates.a);equal(#created,0)
        for _,call in ipairs(calls) do equal(call.method,"GET") end
        native.context=nil
        local pending,run,uploaded,requests=fixture({native},{books={{id=8,title="A Book",author="Author"}}},{enabled=true,creates={a=true}})
        run();assert(pending.choices.a and pending.state.creates.a);equal(pending.state.maps.a,nil);equal(#uploaded,0)
        for _,call in ipairs(requests) do equal(call.method,"GET") end
    end)
    test("an exact title cannot hide a likely owned ebook from destination choices",function()
        local native=row(1);native.title="I Have No Mouth & I Must Scream: Stories";native.authors="Harlan Ellison"
        local e,drain,created,calls=fixture({native},{books={
            {id=8779211,title=native.title,author=native.authors,creation_origin="api"},
            {id=8870437,title="I Have No Mouth and I Must Scream",author=native.authors,creation_origin="uploaded_ebook"}}})
        drain();equal(e.state.maps.a,nil);equal(#e.choices.a.candidates,2);equal(#created,0)
        for _,call in ipairs(calls) do equal(call.method,"GET") end
        e:choose("a",8870437);native.context=nil;drain()
        equal(e.state.maps.a,8870437);equal(#created,1);equal(created[1].book_id,8870437)
    end)
    test("an invalid ISBN checksum cannot override a matching title and author",function()
        local e,drain=fixture({row(1)},{books={{id=8,title="Other",author="Other",product={isbn="9780141439549"}},{id=9,title="Title",author="Author"}}})
        e.state.meta.a={title="Title",authors="Author",isbn="0141439549"}
        drain();equal(e.state.maps.a,9)
    end)
    test("the final page tail uploads once after completion without reopening the book",function()
        local final_page=row(1,1000,17)
        local e,drain,created,calls=fixture({final_page})
        e:reading("a",900);e:complete("a",1004)
        drain()
        equal(#created,2)
        equal(created[1].ended_at,os.date("!%Y-%m-%dT%H:%M:%SZ",1004))
        equal(created[2].started_at,created[1].ended_at)
        assert(e.state.completions[1].done and e.state.acks.row1)
        equal(#e:status().held,0)
        drain()
        equal(#created,2)
        for _,call in ipairs(calls) do
            if call.method=="PATCH" then equal(call.body.items[1].status,"finished") end
        end
    end)
    test("finished books sync sessions once and reopen only for an explicit reread",function()
        local rows={row(1)}
        local e,drain,created,calls=fixture(rows)
        local function readingUpdates()
            local count=0
            for _,call in ipairs(calls) do
                if call.method=="PATCH" and call.body.items[1].status=="currently_reading" then count=count+1 end
            end
            return count
        end
        e:reading("a",900);drain()
        equal(#created,1);equal(readingUpdates(),0)
        e:complete("a",1500)
        rows[#rows+1]=row(2,1600)
        drain();drain()
        equal(#created,2);equal(readingUpdates(),0)
        assert(e.state.completions[1].done)
        equal(#e:status().held,0)
        e:reread("a",1700);drain()
        equal(readingUpdates(),0)
        rows[#rows+1]=row(3,1800)
        drain();drain()
        equal(#created,3);equal(readingUpdates(),1)
    end)
    test("close-flushed rows behind an active cursor upload before completion",function()
        local rows={row(1,1000),row(3,3000)}
        local e,_,created,calls=fixture(rows)
        e:complete("a",2000,true)
        for _=1,100 do
            e:step()
            if #created==1 then break end
        end
        assert(e.scan_done and #created==1)
        table.insert(rows,2,row(2,1100))
        e:rescan()
        e.state.completions[1].wait_for_close=nil
        for _=1,200 do if not e:step() then break end end
        local late,completion
        for i,call in ipairs(calls) do
            if call.method=="POST" and call.path=="/sessions" and call.body.items[1].started_at==os.date("!%Y-%m-%dT%H:%M:%SZ",1100) then late=i end
            if call.method=="PATCH" and call.body.items[1].status=="finished" then completion=i end
        end
        assert(late and completion and late<completion,"native close reading must precede completion")
        assert(e.state.acks.row2 and e.state.completions[1].done)
    end)
    test("a first-page read finalized after marking complete keeps its completion boundary",function()
        local e=fixture({row(1)})
        e:complete("a",2000,true)
        e:reading("a",1000)
        equal(e.state.readthroughs.a[1].completed,2000)
    end)
end
