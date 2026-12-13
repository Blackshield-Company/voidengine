package crpg3d

// The conversations and interactions, in the engine's dialogue script
// (dialogue.odin). `cmd check SKILL DC [adv_if VAR] [dis_if VAR]` asks the
// game for a d20 check by the party member best at SKILL; the result lands
// in the `passed` variable before the next line. `cmd loot ITEM` and
// `cmd done` are the game's too.

STORY :: `
@ilse
Ilse: Travellers. The mill road belongs to Brannoc's cutthroats now.
Ilse: They robbed the shrine on their way through. Clear the road and the village owes you.
* We'll deal with them. -> agree
* What is in it for us? -> haggle
* Tell me about Brannoc. -> lore

@lore
set knows = 1
Ilse: Four of them, camped by the old mill. Brannoc swings an axe; one of them shoots.
Ilse: He bragged at my gate that no one in this valley would dare. Remind him.
* We'll deal with them. -> agree
* What is in it for us? -> haggle

@haggle
cmd check persuasion 13 adv_if knows
> Sera names a price and holds Ilse's gaze.
if passed -> paid
Ilse: Coin when the road is clear. Not before.
goto agree
@paid
set reward = 2
Ilse: Fine. Double, if Brannoc never comes back.

@agree
set quest = 1
Ilse: The shrine chest is jammed since they forced it. You'll want a careful hand.
end

@chest
> The shrine's iron chest. The lock is bent and fouled with rust.
cmd check lockpick 14
> Sera works her picks into the lock.
if passed -> open
> A pick snaps. Aldric sets his shoulder to the lid instead.
cmd check athletics 15 dis_if !quest
> Aldric heaves.
if passed -> open
> It will not give.
end
@open
set chest = 1
> Inside: a healing draught and the shrine's ledger.
cmd loot potion
end

@gate
if !road_clear -> barred
> The mill road is open again. Millbrook can breathe.
cmd done
end
@barred
> Brannoc's men still hold the road.
end
`
