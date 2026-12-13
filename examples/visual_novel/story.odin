package visual_novel

// The story, in the engine's dialogue script language (dialogue.odin).
// Portrait names: ines, tomas; expressions: calm, smile, worried, stern.
// Backgrounds: shore, lamp_room, cliff.

STORY :: `
@start
bg shore
> The storm came in faster than the forecast said.
show ines left calm
Ines: The relay boat won't cross tonight. Not in this.
show tomas right stern
Tomas: Then the lamp stays lit until it can. That's the job.
Ines: You've been keeping it alone since the autumn?
Tomas: Since my brother left. The oil lasts if I'm careful.
* "I'll stay and help you keep it." -> help
* "You should come back to town with me." -> leave
* "Show me how much oil is left." -> oil

@help
set trust += 2
show tomas right smile
Tomas: Help is not something I get offered often.
goto climb

@leave
set trust -= 1
show tomas right stern
Tomas: And leave the channel dark? Three fishing boats are still out.
Ines: ...Then I stay. For tonight.
goto climb

@oil
set oil = 2
show tomas right worried
Tomas: Two drums. Enough for tonight, barely.
Ines: Barely is still enough.
set trust += 1
goto climb

@climb
bg lamp_room
cmd thunder
show ines left worried
> One hundred and twelve steps. The lamp room hums with heat.
Tomas: The wick needs trimming every hour, or the flame smokes the lens.
if oil == 0 -> no_count
Ines: Two drums. We'll make them last.
goto trim
@no_count
Ines: How much oil do we actually have?
Tomas: Enough. Probably.
@trim
* Trim the wick yourself. -> trim_self
* Watch Tomas do it first. -> trim_watch
* Ask about his brother. -> brother ? trust >= 2
* Leave it; the flame looks fine. -> trim_skip

@trim_skip
> The flame looks steady enough. For now.
goto signal

@trim_self
set skill += 1
show ines left smile
> The flame steadies. The beam reaches further out over the water.
goto signal

@trim_watch
show tomas right calm
Tomas: Like this. Short and even. Never cut it flat.
set skill += 1
set trust += 1
goto signal

@brother
show tomas right worried
Tomas: He thought the light was a waste. Ships have radar now, he said.
Tomas: Then the radar on the Marisol failed, two winters ago.
show tomas right calm
Tomas: He came back to the funeral and never said a word to me.
set trust += 1
goto signal

@signal
bg cliff
cmd flash
> Far out, a small light answers: three short, three long.
show ines left worried
Ines: A boat. It's signalling.
if trust >= 3 -> together
if skill >= 1 -> steady
goto ending_lost

@together
show tomas right smile
Tomas: Keep the beam on her. I'll take the lantern down to the cove.
> Together they bring the boat in past the rocks. Its pilot is Tomas's brother.
set ending = 1
goto finale

@steady
show tomas right calm
Tomas: Hold the beam steady. She'll find the channel.
> The boat finds the channel and anchors in the lee of the cliff.
set ending = 2
goto finale

@ending_lost
> The lamp smokes and dims at the worst moment. When it clears, the light at sea is gone.
set ending = 3
goto finale

@finale
bg shore
show ines left calm
if ending == 1 -> fin_together
if ending == 2 -> fin_steady
Ines: We'll keep it better tomorrow.
end
@fin_together
show tomas right smile
Tomas: Two keepers, then. The light deserves that.
end
@fin_steady
Tomas: Come back next storm, courier. The lamp likes you.
end
`
