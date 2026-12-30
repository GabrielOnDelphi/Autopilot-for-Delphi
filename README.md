[![Autopilot for Delphi closes the gap between the AI and your running Delphi app](https://gabrielmoraru.com/wp-content/uploads/2026/10/Logo-Autopilot-Closes-the-Gap-small-robots2-768x429.jpg)](https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi/)

# Autopilot for Delphi

**There is a big gap between Claude and your Delphi app. Autopilot closes it.**

You already work hand in hand with an AI assistant: you give a prompt, the AI writes the code and compiles it. And then it stops dead. It cannot test the program for you. If your program has a button, you have to click it. The AI can’t. The AI needs you at the keyboard to push the buttons and report back.



But what if magic exists? What if the AI could push the buttons itself, without a single change to your forms or your business code?

Autopilot allows the AI to click the buttons, type into the edit boxes, read the labels, click the checkboxes, takes screenshots.
It all happens in the background: Autopilot never moves your mouse, so you keep working while the AI tests your app.



Full program description: **[GabrielMoraru.com/autopilot](https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi/)**.



## How to install it

Ask your AI to install it using [this prompt](https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi/).

## How to use it

**Demos:**  
Ask the AI to run `DemoVCL\Push buttons\Autopilot.PushBtnsDemo.dproj`.
Then ask it: *"List the controls of the Demo app, then click btnIncrement five times and confirm lblIncrement shows the correct answer (5)."*

**Your own app:**   
Ask the AI to wire Autopilot into your project. It will add a single line to your DPR file. That's it.
Then talk to the AI about your app in plain words:

> *"Start my app, open the email and add the newest emails from customers to the Purchases, then press Save"*

**Repeatable GUI tests, with no AI:**   
Your DUnitX tests start the app, click, type, read the labels and check the result with `Assert`.
No AI/no tokens required.
Sample: `DemoVCL\Push buttons\UnitTesting\Autopilot.DemoTests.dproj`.
See [Automated GUI testing in Delphi](https://gabrielmoraru.com/my-delphi-code/automated-gui-testing-delphi/).

## Before the test: compile

The AI must compile your program before it can test it.  
[AgentBuild for Delphi](https://gabrielmoraru.com/my-delphi-code/agentbuild-for-delphi/) (optional) makes that step cheaper: it turns the long MSBuild log into one short JSON answer.  
If the build fails, the AI gets the error, the file and the line, and you pay for fewer tokens.

## Security

- Autopilot is installed only in your Debug builds. You don't have to do anything when you ship your Release build to your customers.
- No open network ports.
- No password or token is stored on your disk. The communication happens only between the AI agent and your app.
- Never reachable from another computer - the pipe refuses every client that comes through the network.

Details: [Security](https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi/#security).

## Supported platforms

- Delphi: 10.3 Rio to 13 Florence. Users report that it works on Delphi 10.2 too.
- Platforms: Win32/64 (VCL and FMX), Android (FMX). Mac to be added soon.
- Claude Code, Kai, Claude Desktop, Cursor, Cline.
- No third-party dependencies - only PAS code in a single small folder.

## Related topics

* [How does it compare with Embarcadero Kai?](https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi-details/#kai)
* [How it works](https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi-details/#how-it-works)
* [The tools the AI calls](https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi-details/#tools)
* [Native OS dialogs](https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi-details/#native-dialogs)
* [What it deliberately doesn't do](https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi-details/#limits)
* [Found a bug?](https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi-details/#found-a-bug)
* [Automated GUI testing in Delphi](https://gabrielmoraru.com/my-delphi-code/automated-gui-testing-delphi/)
* [BadgerPilot](https://github.com/habanada/BadgerPilot) - a companion tool by another author: the AI builds and debugs your project inside the Delphi IDE, then Autopilot clicks through the running program
* [What's new](https://gabrielmoraru.com/my-delphi-code/autopilot-for-delphi-whats-new/)
* [License](LICENSE)



## About the author

Gabriel Moraru is an electronics engineer with an M.Sc. in Software Engineering, Embarcadero MVP and the author of [LightSaber](https://github.com/GabrielOnDelphi/Delphi-LightSaber), a popular open-source Delphi library.
He also wrote *Delphi in All Its Glory*, a five-book series (2,000+ pages) that goes from beginner Delphi to cross-platform FMX and [AI-assisted development](https://gabrielmoraru.com/the-delphi-in-all-its-glory-book-5-ai-assisted-development-for-delphi/).
His work ranges from medical software and bioinformatics to robotics.
More: [GabrielMoraru.com/about-me](https://gabrielmoraru.com/about-me/).



## Your support

Did Autopilot change your life? 😊  
Give it a star on GitHub.

![Even the AI knows which button to click: give Autopilot for Delphi a star](Resources/Star%20bringer.jpg)
