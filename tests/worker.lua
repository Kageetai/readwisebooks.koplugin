return function(test,equal)
    local ffi,JSON=require("ffi"),require("json")
    ffi.cdef[[
        int pipe(int fds[2]); int fork(void); int getpid(void);
        int close(int fd); long read(int fd, void *buf, unsigned long count);
        long write(int fd, const void *buf, unsigned long count);
        int waitpid(int pid, int *status, int options); int kill(int pid, int sig);
        int setpgid(int pid, int pgid);
        int usleep(unsigned int usec); int ioctl(int fd, unsigned long request, ...);
        void _exit(int status);
    ]]
    local C=ffi.C
    local queued,children,start_delay={},{},0
    local scheduled_delay
    local native={}
    -- Exercise real fork/pipe I/O without needing KOReader's host drivers.
    function native.runInSubProcess(task,with_pipe)
        assert(with_pipe)
        local fds=ffi.new("int[2]");assert(C.pipe(fds)==0)
        local pid=C.fork();assert(pid>=0)
        if pid==0 then
            C.close(fds[0]);C.usleep(start_delay);C.setpgid(0,0)
            pcall(task,tonumber(C.getpid()),tonumber(fds[1]));C._exit(0)
        end
        C.close(fds[1]);children[tonumber(pid)]=true
        return tonumber(pid),tonumber(fds[0])
    end
    function native.isSubProcessDone(pid)
        local status=ffi.new("int[1]")
        local result=C.waitpid(pid,status,1)
        if result~=0 then children[pid]=nil;return true end
        return false
    end
    function native.terminateSubProcess(pid) if not native.isSubProcessDone(pid) then C.kill(-pid,9) end end
    function native.getNonBlockingReadSize(fd)
        local size=ffi.new("int[1]")
        local request=ffi.os=="OSX" and 0x4004667f or 0x541b
        assert(C.ioctl(fd,request,size)==0)
        return tonumber(size[0])
    end
    function native.writeToFD(fd,data,close)
        local size=tonumber(C.write(fd,data,#data))
        if close then C.close(fd) end
        return size==#data
    end
    local old_native,old_ui=package.loaded["ffi/util"],package.loaded["ui/uimanager"]
    package.loaded["ffi/util"]=native
    package.loaded["ui/uimanager"]={
        scheduleIn=function(_,delay,fn) scheduled_delay=delay;queued[#queued+1]=fn end,
        nextTick=function(_,fn) queued[#queued+1]=fn end,
        unschedule=function(_,fn) for i=#queued,1,-1 do if queued[i]==fn then table.remove(queued,i) end end end,
    }
    local Worker=dofile("readwisebooks_worker.lua")
    local function tick()
        local fn=table.remove(queued,1)
        if fn then fn() end
        C.usleep(1000)
    end
    local function drain(done)
        for _=1,10000 do if done() then return end;tick() end
        error("worker did not finish")
    end
    test("background request runs in another process while the UI can continue",function()
        local worker=Worker.new()
        local pid,answer,interactive=tonumber(C.getpid()),nil,false
        worker:run(function()
            C.usleep(50000)
            return {pid=tonumber(C.getpid()),results={},next=JSON.util.null}
        end,function(result) answer=result end)
        equal(answer,nil)
        interactive=true
        drain(function() return answer~=nil end)
        assert(interactive and answer.pid~=pid)
        equal(answer.next,JSON.util.null)
        equal(worker.busy,false)
    end)
    test("large worker responses drain without blocking on a full pipe",function()
        local worker,answer=Worker.new()
        worker:run(function() return {data=string.rep("x",200000)} end,function(result) answer=result end)
        drain(function() return answer~=nil end)
        equal(#answer.data,200000)
    end)
    test("worker errors are sanitized and HTTP retry details survive",function()
        local worker,err=Worker.new()
        worker:run(function() error("secret-token") end,function(_,message) err=message end)
        drain(function() return err~=nil end)
        assert(not err:find("secret-token",1,true))
        local finished=false
        worker:run(function() return nil,"Rate limited",429,90 end,function(result,message,status,retry)
            equal(result,nil);equal(message,"Rate limited");equal(status,429);equal(retry,90);finished=true
        end)
        drain(function() return finished end)
    end)
    test("cancelling a request finishes once and reaps its child",function()
        local worker,calls=Worker.new(),0
        worker:run(function() C.usleep(500000);return true end,function(result,message)
            equal(result,nil);assert(message);calls=calls+1
        end)
        worker:cancel();worker:cancel()
        drain(function() return next(children)==nil end)
        for _=1,5 do tick() end
        equal(calls,1);equal(worker.busy,false)
    end)
    test("cancellation before child initialization prevents the HTTP task from starting",function()
        local marker=ffi.new("int[2]");assert(C.pipe(marker)==0)
        local worker=Worker.new()
        start_delay=50000
        worker:run(function() C.write(marker[1],"x",1);return true end,function() end)
        start_delay=0
        worker:cancel()
        drain(function() return next(children)==nil end)
        local written=native.getNonBlockingReadSize(tonumber(marker[0]))
        C.close(marker[0]);C.close(marker[1])
        equal(written,0)
    end)
    test("fork failure reports asynchronously without running HTTP on the UI",function()
        local original=native.runInSubProcess
        native.runInSubProcess=function() return false,"fork failed" end
        local worker,finished=Worker.new(),false
        worker:run(function() error("must not run") end,function(result,message)
            equal(result,nil);assert(message);finished=true
        end)
        equal(finished,false)
        drain(function() return finished end)
        native.runInSubProcess=original
    end)
    test("cancelled deferred callbacks cannot finish a newer request",function()
        local original=native.runInSubProcess
        native.runInSubProcess=function() return false,"fork failed" end
        local worker,first,second=Worker.new(),0,0
        worker:run(function() return true end,function() first=first+1 end)
        worker:cancel()
        native.runInSubProcess=original
        worker:run(function() return true end,function(result) equal(result,true);second=second+1 end)
        drain(function() return second==1 end)
        equal(first,1);equal(second,1)
    end)
    test("hung workers time out and are collected without blocking the UI",function()
        local worker,finished=Worker.new(),false
        worker:run(function() C.usleep(500000);return true end,function(result,message)
            equal(result,nil);assert(message:find("timed out",1,true));finished=true
        end)
        equal(scheduled_delay,.25)
        tick()
        equal(scheduled_delay,.25)
        equal(finished,false)
        local time=os.time
        os.time=function() return time()+21 end
        tick()
        os.time=time
        assert(finished)
        drain(function() return next(children)==nil end)
    end)
    test("malformed worker output reports failure instead of a successful upload",function()
        local original=native.writeToFD
        native.writeToFD=function(fd) return original(fd,"incomplete JSON",true) end
        local worker,finished=Worker.new(),false
        worker:run(function() return true end,function(result,message)
            equal(result,nil);assert(message);finished=true
        end)
        native.writeToFD=original
        drain(function() return finished end)
    end)
    test("file transfers can use a longer worker deadline without changing normal requests",function()
        local worker,finished=Worker.new(),false
        worker:run(function() C.usleep(500000);return true end,function(_,message)
            assert(message:find("timed out",1,true));finished=true
        end,610)
        local time=os.time
        os.time=function() return time()+21 end
        tick();equal(finished,false)
        os.time=function() return time()+611 end
        tick();os.time=time
        equal(finished,true)
        drain(function() return next(children)==nil end)
    end)
    drain(function() return next(children)==nil end)
    package.loaded["ffi/util"],package.loaded["ui/uimanager"]=old_native,old_ui
end
