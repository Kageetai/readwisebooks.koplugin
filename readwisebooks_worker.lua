local ffi=require("ffi")
local native=require("ffi/util")
local UIManager=require("ui/uimanager")
local JSON=require("json")
local IDLE_POLL_INTERVAL=.25
local Worker={}
Worker.__index=Worker

function Worker.new() return setmetatable({busy=false},Worker) end

function Worker:run(task,callback,deadline)
    assert(not self.busy,"Readwise request already running")
    self.busy=true
    local chunks,size,started,active={},0,os.time(),true
    local pid,fd=native.runInSubProcess(function(_,output)
        local ok,result,err,status,retry=pcall(task)
        if not ok then result,err=nil,"Background request failed. Check connectivity and retry." end
        native.writeToFD(output,JSON.encode({result=result,error=err,status=status,retry=retry}),true)
    end,true)
    local poll,finish
    local function collect()
        if not native.isSubProcessDone(pid) then UIManager:scheduleIn(1,collect) end
    end
    finish=function(result,err,status,retry,terminate)
        if not active then return end
        active=false
        if poll then UIManager:unschedule(poll) end
        if pid then
            -- HTTP creates no children; kill the owned PID even before its group is initialized.
            if terminate and not native.isSubProcessDone(pid) then ffi.C.kill(pid,9) end
            ffi.C.close(fd)
            collect()
        end
        self.busy,self.cancel_request=false,nil
        callback(result,err,status,retry)
    end
    self.cancel_request=function() finish(nil,"Request interrupted. Pending uploads are kept for safe reconciliation.",nil,nil,true) end
    if not pid then
        UIManager:nextTick(function() finish(nil,"Could not start a background request. Retry sync.") end)
        return
    end
    poll=function()
        if not active then return end
        local done=native.isSubProcessDone(pid)
        local available=native.getNonBlockingReadSize(fd)
        if available==nil then finish(nil,"Background response unavailable. Retry sync.",nil,nil,true);return end
        if available>0 then
            local count=math.min(available,65536)
            local buffer=ffi.new("char[?]",count)
            local read=tonumber(ffi.C.read(fd,buffer,count))
            if read<=0 then finish(nil,"Background response could not be read. Retry sync.",nil,nil,true);return end
            chunks[#chunks+1]=ffi.string(buffer,read);size=size+read
            if size>4*1024*1024 then finish(nil,"Background response exceeded its size limit.",nil,nil,true);return end
            -- Drain only the bytes already available; never wait for the child to write.
            if read<available then done=false end
        end
        if done then
            local ok,result=pcall(JSON.decode,table.concat(chunks))
            if not ok or type(result)~="table" then finish(nil,"Background request ended without a valid response. Retry sync.");return end
            finish(result.result,result.error,result.status,result.retry)
        elseif os.time()-started>=(deadline or 20) then
            finish(nil,"Background request timed out. Check Wi-Fi and retry.",nil,nil,true)
        else
            -- Drain flowing responses faster so a full pipe doesn't stall the worker.
            UIManager:scheduleIn(available>0 and .05 or IDLE_POLL_INTERVAL,poll)
        end
    end
    UIManager:scheduleIn(IDLE_POLL_INTERVAL,poll)
end

function Worker:cancel() if self.cancel_request then self.cancel_request() end end

return Worker
