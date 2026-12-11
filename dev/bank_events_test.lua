-- Run with lua5.4 dev/bank_events_test.lua from the repository root.
-- A stand-in for the DB runner lets this check which side of the commit can announce,
-- and that the event uses the committed row even when the current balance has changed.
local threads, notifications, exportsByName, ledger = {}, {}, {}, {}
local writes, commitOK, writtenAmount = nil, true, nil

function GetCurrentResourceName() return 'whip_core' end
function exports(name, fn) exportsByName[name] = fn end
function CreateThread(fn) threads[#threads + 1] = fn end
function WhipEmit(name, payload) notifications[#notifications + 1] = { name = name, payload = payload } end
function DbBool(value) return value == true or value == 1 end

local function positive(value)
    return type(value) == 'number' and math.type(value) == 'integer' and value > 0 and value or nil
end
Sanitize = { amount = positive, id = positive }
Stores = {
    commitWithAction = function(queries)
        writes = queries
        writtenAmount = queries[1].values[1]
        return commitOK, 'fixture rollback'
    end,
}
MySQL = {
    scalar = { await = function() return 765 end },
    query = { await = function(sql, params)
        assert(sql:find('bank_transactions', 1, true))
        if sql:find('WHERE `txId`', 1, true) then
            return { ledger[params[1]] }
        end
        local out = {}
        for _, operation in ipairs(params) do
            for _, row in ipairs(ledger) do
                if row.operationId == operation then out[#out + 1] = row end
            end
        end
        return out
    end },
}

dofile('server/bank.lua')
Bank.GetAccount = function(id) return { accountId = id, balance = 40, ownerCharId = 80, type = 'savings' } end
Bank.HasPermission = function() return true end
Bank.notOwnOther = function() return true end

-- A failed payment neither changes the legacy event nor wakes the announcer.
commitOK = false
assert(not Bank.SystemWithdraw(5, 10, 'rollback', 81, 'example'))
assert(#notifications == 0 and #threads == 0)

-- A real debit returns before the new reader runs. Its exact balance and owner
-- come from the ledger, independently of the latest balance cache.
commitOK = true
assert(Bank.SystemWithdraw(5, 10, 'bill', 81, 'example'))
local values = writes[2].values
assert(values[1] == true and values[2] == 81 and values[3] == writtenAmount and values[7] == 'example')
assert(#notifications == 1 and notifications[1].payload.newBalance == 765 and #threads == 1)
ledger[1] = {
    txId = 1, operationId = values[6], type = 'withdraw', amount = 10, message = 'bill',
    sourceResource = 'example', actorCharId = 81, fromAccountId = 5, fromOwnerCharId = 80,
    fromAccountType = 'savings', fromBalance = 30, createdAt = 100,
}
table.remove(threads, 1)()
assert(#notifications == 2 and notifications[2].name == 'whip_core:bank:transactionCommitted')
local payload = notifications[2].payload
assert(payload.from.balanceAfter == 30 and payload.from.ownerCharId == 80 and payload.actorCharId == 81)
assert(payload.sourceResource == 'example' and payload.to == nil and payload.txId == 1)

-- A held debit can be resized. The balance UPDATE and the ledger row carry
-- the final amount together. Preparing the payment sends nothing.
local queries = assert(Bank.prepareWithdraw(5, 9, 81, 'held', 'example'))
Bank.setDebitAmount(queries, 4)
assert(queries[1].values[1] == 4 and queries[2].values[3] == 4 and #threads == 0)

local saved = exportsByName.GetBankTransaction(1)
assert(saved.txId == payload.txId and saved.from.balanceAfter == payload.from.balanceAfter)
assert(not exportsByName.GetBankTransaction(0))
assert(not exportsByName.GetBankTransaction(2))
print('OK — committed bank notification, rollback, held debit and ledger lookup')
