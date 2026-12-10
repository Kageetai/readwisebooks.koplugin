return function(test,equal)
    local Upload=require("readwisebooks_upload")
    local function fixture(record)
        local state={epub_uploads=record and { ["book.epub"]=record } or {},maps={book=8},acks={row=9},meta={book={isbn="9781984877932"}}}
        local calls,saves,puts={},0,0
        local remote={id=10,upload_status="pending",file_name="book.epub",expires_at="2099-01-01T00:00:00Z"}
        local file={file_name="book.epub",size=12,digest="hash"}
        local options={}
        local engine=Upload.new(state,function(method,path,body)
            if path=="/books?ids=8" then
                options.lookups=(options.lookups or 0)+1
                if options.book_error then return nil,"offline" end
                return {results=options.books or {{id=8,status="currently_reading",product={isbn=options.isbn or "9781984877932"}}}}
            end
            calls[#calls+1]={method,path,body}
            if options.error then return nil,"offline" end
            if method=="GET" then
                return {results=options.missing and {} or {remote},next=require("json").util.null}
            elseif path=="/uploads" then
                assert(state.epub_uploads["book.epub"],"save intent before creating")
                return {results={{status="created",upload=remote,upload_url="https://readwise-assets.s3.amazonaws.com/file?signature=x",
                    upload_headers={["Content-Type"]="application/epub+zip",["Content-Length"]="12"}}}}
            else
                assert(state.epub_uploads["book.epub"].stage=="completing","save completion intent")
                if options.complete_error then return nil,"completion interrupted" end
                remote.upload_status=options.processing and "processing" or "ready"
                remote.book={id=99}
                return {results={{status="processing",upload=remote}}}
            end
        end,function(path,record)
            equal(path,"book.epub");equal(record.id,10)
            equal(record.stage,"putting");puts=puts+1
            if options.put_error then return nil,"transfer interrupted" end
            return true
        end,function() saves=saves+1;if options.save_error then error("disk full") end end,
        function() return file end)
        return engine,state,calls,options,remote,file,function() return puts,saves end
    end
    test("conflicting EPUB ISBNs stop before creating an upload, even when one matches",function()
        local e,s,c,_,_,_,counts=fixture()
        e.request=function(method,path)
            c[#c+1]={method,path}
            assert(method=="GET" and path=="/books?ids=8","must not create an upload")
            return {results={{id=8,status="currently_reading",product={isbn="9781984877932"}}}}
        end
        local ok,err,restart,confirmation=e:run("book.epub","book",false,
            {identifiers="isbn:9781473569270\n9781984877932\nuuid:1234567890"})
        equal(ok,nil);assert(err:find("9781473569270",1,true));assert(err:find("9781984877932",1,true))
        assert(not restart);assert(confirmation);equal(#c,1);equal(counts(),0)
        equal(s.epub_uploads["book.epub"],nil);equal(s.maps.book,8);equal(s.acks.row,9)
    end)
    local function saved(stage)
        return {id=10,stage=stage,file={file_name="book.epub",size=12,digest="hash"},
            upload_url="https://readwise-assets.s3.amazonaws.com/file?signature=x",
            upload_headers={["Content-Type"]="application/epub+zip",["Content-Length"]="12"},expires_at="2099-01-01T00:00:00Z"}
    end
    test("EPUB upload saves each mutation and preserves reading links and acknowledgments",function()
        local e,s,c,_,_,_,counts=fixture()
        local message=assert(e:run("book.epub","book"))
        assert(message:find("merge",1,true));equal(s.maps.book,8);equal(s.acks.row,9)
        equal(c[1][2],"/uploads");equal(c[2][2],"/uploads/complete")
        equal(c[2][3].items[1].id,10);equal(c[2][3].items[1].status,nil)
        local puts,saves=counts();equal(puts,1);assert(saves>=4)
        equal(s.epub_uploads["book.epub"].stage,"ready")
    end)
    test("saved ready and processing uploads are checked without another file transfer",function()
        for _,status in ipairs{"ready","processing"} do
            local e,s,c,o,r,_,counts=fixture(saved("completing"))
            r.upload_status=status;r.book=status=="ready" and {id=99} or nil
            o.processing=true
            assert(e:run("book.epub","book"))
            for _,call in ipairs(c) do equal(call[1],"GET") end
            equal(counts(),0);equal(s.maps.book,8)
        end
    end)
    test("an interrupted PUT reuses the saved slot and an interrupted completion only completes",function()
        for _,stage in ipairs{"putting","completing"} do
            local e,_,c,_,_,_,counts=fixture(saved(stage))
            assert(e:run("book.epub","book"))
            equal(c[1][1],"GET");equal(c[1][2],"/uploads?ids=10")
            for _,call in ipairs(c) do assert(call[2]~="/uploads") end
            equal(counts(),stage=="putting" and 1 or 0)
        end
    end)
    test("lost completion stays uncertain until checked on a later manual action",function()
        local e,s,c,o,r,_,counts=fixture()
        o.complete_error=true
        local message,err=e:run("book.epub","book")
        equal(message,nil);assert(err);equal(s.epub_uploads["book.epub"].stage,"completing")
        o.complete_error=false;r.upload_status="ready";r.book={id=99}
        assert(e:run("book.epub","book"));equal(counts(),1)
        equal(c[#c][1],"GET")
    end)
    test("changed files cannot reuse or replace a saved upload",function()
        local e,_,c,_,_,file,counts=fixture(saved("putting"))
        file.digest="different"
        local ok,err=e:run("book.epub","book")
        equal(ok,nil);assert(err:find("changed",1,true));equal(#c,0);equal(counts(),0)
    end)
    test("equivalent ISBN-10 and ISBN-13 identifiers upload without a warning",function()
        local e,s,_,o=fixture()
        assert(e:run("book.epub","book",false,{isbn="1-9848-7793-3",identifiers="urn:isbn:9781984877932\nuuid:1234567890"}))
        equal(o.lookups,1);equal(s.epub_uploads["book.epub"].stage,"ready")
    end)
    test("different or unavailable ISBNs require confirmation before any upload mutation",function()
        for _,props in ipairs{{isbn="9781473569270"},{},{isbn="9781984877930"}} do
            local e,s,c,_,_,_,counts=fixture()
            local ok,err,restart,confirmation=e:run("book.epub","book",false,props)
            equal(ok,nil);assert(err);assert(not restart);assert(confirmation)
            equal(#c,0);equal(counts(),0);equal(s.epub_uploads["book.epub"],nil)
            assert(e:run("book.epub","book",false,props,confirmation))
            equal(counts(),1);equal(s.maps.book,8);equal(s.acks.row,9)
        end
        local e,_,c,o=fixture();o.books={{id=8,status="currently_reading"}}
        local ok,err,_,confirmation=e:run("book.epub","book")
        equal(ok,nil);assert(err);assert(confirmation);equal(#c,0)
    end)
    test("an edition confirmation cannot authorize changed bytes or a changed remote edition",function()
        local e,s,c,o,_,file,counts=fixture()
        local props={isbn="9781473569270"}
        local _,_,_,confirmation=e:run("book.epub","book",false,props)
        file.digest="different"
        local ok,_,_,again=e:run("book.epub","book",false,props,confirmation)
        equal(ok,nil);assert(again~=confirmation);equal(counts(),0);equal(#c,0)
        file.digest="hash";o.isbn="9780140328721"
        ok,_,_,again=e:run("book.epub","book",false,props,confirmation)
        equal(ok,nil);assert(again~=confirmation);equal(s.epub_uploads["book.epub"],nil)
        o.isbn=nil;props.identifiers="9780140328721"
        ok,_,_,again=e:run("book.epub","book",false,props,confirmation)
        equal(ok,nil);assert(again~=confirmation)
    end)
    test("failed, deleted or malformed linked-book lookups never start an upload",function()
        for _,mode in ipairs{"offline","missing","wrong","deleted"} do
            local e,s,c,o,_,_,counts=fixture()
            if mode=="offline" then o.book_error=true
            elseif mode=="missing" then o.books={}
            else o.books={{id=mode=="wrong" and 9 or 8,status=mode=="deleted" and "deleted" or "currently_reading"}} end
            local ok,err,_,confirmation=e:run("book.epub","book")
            equal(ok,nil);assert(err);equal(confirmation,nil);equal(#c,0);equal(counts(),0)
            equal(s.epub_uploads["book.epub"],nil)
        end
    end)
    test("saved upload recovery bypasses edition preflight and unlinked books need no comparison",function()
        for _,stage in ipairs{"putting","completing","ready"} do
            local e,_,_,o,remote=fixture(saved(stage));o.book_error=true
            if stage=="ready" then remote.upload_status="ready";remote.book={id=99} end
            assert(e:run("book.epub","book",false,{}));equal(o.lookups,nil)
        end
        local e,s,_,o=fixture();s.maps.book=nil
        assert(e:run("book.epub","book",false,{}));equal(o.lookups,nil)
    end)
    test("failed lookups and missing uploads after completion never authorize a fresh create",function()
        for _,mode in ipairs{"error","missing"} do
            local e,_,c,o,_,_,counts=fixture(saved("completing"))
            o[mode]=true
            local ok,err,restart=e:run("book.epub","book",true)
            equal(ok,nil);assert(err);assert(not restart);equal(#c,1);equal(counts(),0)
        end
    end)
    test("a confirmed failed upload needs an explicit fresh-upload choice and is rechecked",function()
        local e,_,c,_,r=fixture(saved("completing"));r.upload_status="failed"
        local ok,err,restart=e:run("book.epub","book")
        equal(ok,nil);assert(err);equal(restart,true);equal(#c,1)
        r.upload_status="ready";r.book={id=99}
        assert(e:run("book.epub","book",true));equal(#c,2)
    end)
    test("failed settings persistence stops before network mutation",function()
        local e,_,c,o,_,_,counts=fixture();o.save_error=true
        assert(not pcall(e.run,e,"book.epub","book"));equal(#c,0);equal(counts(),0)
    end)
    test("an in-memory upload ID after a failed save cannot bypass the PUT write barrier",function()
        local e,s,_,_,_,_,counts=fixture()
        local save=e.save
        e.save=function()
            if s.epub_uploads["book.epub"].id then error("disk full after create") end
            save()
        end
        assert(not pcall(e.run,e,"book.epub","book"));equal(counts(),0)
        assert(not pcall(e.run,e,"book.epub","book"));equal(counts(),0)
    end)
    test("expired transfers without verified bytes never complete the storage object",function()
        local record=saved("putting");record.expires_at="2000-01-01T00:00:00Z"
        local e,_,c,_,r,_,counts=fixture(record);r.expires_at=record.expires_at
        local ok,err,restart=e:run("book.epub","book")
        equal(ok,nil);assert(err);equal(restart,true);equal(counts(),0);equal(#c,1)
    end)
    test("verified file transfers can complete after the signed PUT URL expires",function()
        local record=saved("uploaded");record.expires_at="2000-01-01T00:00:00Z"
        local e,_,c,_,r,_,counts=fixture(record);r.expires_at=record.expires_at
        assert(e:run("book.epub","book"));equal(counts(),0);equal(c[2][2],"/uploads/complete")
    end)
    test("PUT success is saved before any completion request",function()
        local e,s=fixture()
        local save=e.save
        local verified=false
        e.save=function()
            if s.epub_uploads["book.epub"].stage=="uploaded" then verified=true end
            save()
        end
        assert(e:run("book.epub","book"));assert(verified)
    end)
    test("missing uncompleted slots can restart but never after a failed lookup",function()
        local e,_,_,o=fixture(saved("putting"));o.missing=true
        local ok,err,restart=e:run("book.epub","book")
        equal(ok,nil);assert(err);equal(restart,true)
    end)
    test("a lost create response needs an explicit fresh choice because its empty slot is abandoned",function()
        local e,s,c,o,_,_,counts=fixture();o.error=true
        equal(e:run("book.epub","book"),nil)
        equal(s.epub_uploads["book.epub"].stage,"creating");equal(counts(),0)
        o.error=false
        local ok,err,restart=e:run("book.epub","book")
        equal(ok,nil);assert(err);equal(restart,true);equal(#c,1)
        assert(e:run("book.epub","book",true));equal(counts(),1)
        equal(c[1][2],"/uploads");equal(c[2][2],"/uploads")
    end)
    test("invalid upload statuses cannot authorize a transfer or a fresh upload",function()
        for _,status in ipairs{"unknown","ready"} do
            local e,_,c,_,r,_,counts=fixture(saved("putting"));r.upload_status=status
            local ok,err,restart=e:run("book.epub","book",true)
            equal(ok,nil);assert(err);assert(not restart);equal(#c,1);equal(counts(),0)
        end
    end)
    test("file inspection rejects unsupported, empty and oversized files and hashes in chunks",function()
        local previous=package.loaded["ffi/sha2"]
        local chunks={}
        package.loaded["ffi/sha2"]={sha256=function() return function(chunk)
            if chunk then assert(#chunk<=65536);chunks[#chunks+1]=chunk else return "hash:"..table.concat(chunks) end
        end end}
        local path=os.tmpname()..".EPUB"
        equal(Upload.inspect("book.pdf"),nil)
        local file=assert(io.open(path,"wb"));file:close()
        equal(Upload.inspect(path),nil)
        file=assert(io.open(path,"wb"));file:seek("set",500000000);file:write("x");file:close()
        equal(Upload.inspect(path),nil)
        local bytes=string.rep("x",70000)
        file=assert(io.open(path,"wb"));file:write(bytes);file:close()
        local info=assert(Upload.inspect(path));equal(info.size,#bytes);equal(info.digest,"hash:"..bytes)
        assert(info.file_name:match("%.epub$"));equal(#chunks,2)
        os.remove(path);package.loaded["ffi/sha2"]=previous
    end)
end
