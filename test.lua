print('开始测试', _VERSION)

dofile 'test/util.lua'
dofile 'test/proxy.lua'
dofile 'test/rtable.lua'
dofile 'test/priority-queue.lua'
dofile 'test/active-pool.lua'
dofile 'test/linked.lua'
dofile 'test/pathtable.lua'
dofile 'test/cltable.lua'
dofile 'test/gtable.lua'
dofile 'test/sandbox.lua'
dofile 'test/tamper-checker.lua'
dofile 'test/serialization.lua'
dofile 'test/class.lua'
dofile 'test/attribute.lua'
--dofile 'test/txml.lua'
dofile 'test/trecursive.lua'
dofile 'test/thex.lua'
dofile 'test/smerger.lua'
dofile 'test/pool.lua'
dofile 'test/path-recoder.lua'
dofile 'test/merge-files.lua'
dofile 'test/big-number-y3.lua'
dofile 'test/base64.lua'
dofile 'test/aes.lua'
dofile 'test/spatial-hash.lua'

-- 这个太慢了，最后测试
--dofile 'test/thex2.lua'

print('测试全部完成')
