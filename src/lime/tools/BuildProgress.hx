package lime.tools;

import haxe.crypto.Base64;
import haxe.Timer;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.io.Eof;
import haxe.io.Input;
import hxp.Haxelib;
import hxp.HostPlatform;
import hxp.Log;
import hxp.Path;
import hxp.System;
import sys.FileSystem;
import sys.io.Process;
#if target.threaded
import sys.thread.Thread;
#end

private typedef ProcessOutput =
{
	var stream:String;
	var done:Bool;
	@:optional var line:String;
	@:optional var error:String;
}

class BuildProgress
{
	public static function runHaxe(args:Array<String>, label:String):Int
	{
		var haxeArgs = args.copy();
		if (haxeArgs.indexOf("-v") == -1 && haxeArgs.indexOf("--verbose") == -1)
		{
			haxeArgs.push("-v");
		}

		return run("haxe", haxeArgs, "", label, true);
	}

	public static function runCommand(path:String, command:String, args:Array<String>, label:String, printCommand:Bool = false):Int
	{
		if (System.dryRun)
		{
			return System.runCommand(path, command, args, true, false, printCommand);
		}

		if (printCommand)
		{
			var message = command;
			for (arg in args)
			{
				message += arg.indexOf(" ") > -1 ? ' "$arg"' : " " + arg;
			}
			Log.println(message);
		}

		var code = run(command, args, path, label, false);
		if (code != 0)
		{
			throw("Error running: " + command + " " + args.join(" ") + " [" + path + "]");
		}
		return code;
	}

	public static function runHaxelib(path:String, args:Array<String>, label:String):Int
	{
		if (System.dryRun)
		{
			return Haxelib.runCommand(path, args);
		}

		var command = "haxelib";
		var commandArgs = args.copy();

		if (Haxelib.pathOverrides.exists("haxelib"))
		{
			var script = Path.combine(Haxelib.pathOverrides.get("haxelib"), "run.n");
			if (!FileSystem.exists(script))
			{
				Log.error("Cannot find haxelib script: " + script);
				return 1;
			}

			command = "neko";
			commandArgs.unshift(script);
		}

		return run(command, commandArgs, path, label, false);
	}

	private static function run(command:String, args:Array<String>, path:String, label:String, parseHaxeOutput:Bool):Int
	{
		if (System.dryRun)
		{
			return System.runCommand(path, command, args);
		}

		var batchPath = findWindowsBatchCommand(path, command);
		if (batchPath != null)
		{
			var scriptStatements = [];
			var scriptArguments = [];
			var script = "$command = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('"
				+ Base64.encode(Bytes.ofString(batchPath))
				+ "')); ";
			for (index in 0...args.length)
			{
				var variable = "LIME_BUILD_PROGRESS_ARG_" + index;
				var batchArgument = StringTools.replace(args[index], "\"", "\"\"");
				var encodedArgument = Base64.encode(Bytes.ofString(batchArgument));
				scriptStatements.push("$env:" + variable + " = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('"
					+ encodedArgument
					+ "'))");
				scriptArguments.push("'\"%" + variable + "%\"'");
			}
			script += scriptStatements.join("; ")
				+ "; $arguments = @("
				+ scriptArguments.join(",")
				+ "); & $command @arguments; exit $LASTEXITCODE";
			command = "powershell.exe";
			args = ["-NoProfile", "-NonInteractive", "-Command", script];
		}

		#if target.threaded
		var oldPath = "";
		if (path != null && path != "")
		{
			if (!FileSystem.exists(path) || !FileSystem.isDirectory(path))
			{
				Log.error('The specified target path "$path" does not exist');
				return 1;
			}

			oldPath = Sys.getCwd();
			Sys.setCwd(path);
		}

		var process:Process;
		try
		{
			process = new Process(command, args);
		}
		catch (e:Dynamic)
		{
			if (oldPath != "")
			{
				Sys.setCwd(oldPath);
			}
			throw e;
		}

		if (oldPath != "")
		{
			try
			{
				Sys.setCwd(oldPath);
			}
			catch (e:Dynamic)
			{
				process.kill();
				process.close();
				throw e;
			}
		}

		var mainThread = Thread.current();
		Thread.create(function()
		{
			readOutput(process.stdout, "stdout", mainThread);
		});
		Thread.create(function()
		{
			readOutput(process.stderr, "stderr", mainThread);
		});

		var display = new BuildProgressDisplay(label, Log.verbose, Log.enableColor);
		var stdoutDone = false;
		var stderrDone = false;
		var outputError:String = null;
		var exitCode:Int = 1;

		while (!stdoutDone || !stderrDone)
		{
			var message:ProcessOutput = cast Thread.readMessage(false);
			if (message == null)
			{
				display.tick();
				Sys.sleep(0.04);
				continue;
			}

			var handled = 0;
			while (message != null && handled < 128)
			{
				handled++;
				if (message.stream == "stdout")
					stdoutDone = message.done;
				else
					stderrDone = message.done;

				if (message.error != null)
				{
					outputError = message.error;
					process.kill();
				}
				else if (!message.done && message.line != null)
				{
					handleOutput(display, message.stream, message.line, parseHaxeOutput);
				}

				message = cast Thread.readMessage(false);
			}

			display.tick();
		}

		var result = process.exitCode();
		if (result != null)
			exitCode = result;
		process.close();
		display.finish(exitCode == 0);

		if (outputError != null)
		{
			throw "Unable to read build output: " + outputError;
		}

		return exitCode;
		#else
		Log.println(label + "...");
		return System.runCommand(path, command, args);
		#end
	}

	private static function findWindowsBatchCommand(path:String, command:String):String
	{
		if (System.hostPlatform != HostPlatform.WINDOWS || command == null || command == "")
			return null;

		var lowerCommand = command.toLowerCase();
		if (StringTools.endsWith(lowerCommand, ".bat") || StringTools.endsWith(lowerCommand, ".cmd"))
		{
			if (isAbsolutePath(command))
				return FileSystem.exists(command) ? command : null;

			var relativePath = Path.combine(path == null ? "" : path, command);
			if (FileSystem.exists(relativePath))
				return FileSystem.fullPath(relativePath);
			if (FileSystem.exists(command))
				return FileSystem.fullPath(command);

			var pathEntries = Sys.getEnv("PATH");
			if (pathEntries != null)
			{
				for (entry in pathEntries.split(";"))
				{
					entry = StringTools.trim(entry);
					if (entry.length > 1 && StringTools.startsWith(entry, "\"") && StringTools.endsWith(entry, "\""))
						entry = entry.substr(1, entry.length - 2);

					var candidate = Path.combine(entry, command);
					if (FileSystem.exists(candidate))
						return FileSystem.fullPath(candidate);
				}
			}

			return null;
		}

		var extensionIndex = command.lastIndexOf(".");
		var separatorIndex = command.lastIndexOf("/");
		if (command.lastIndexOf("\\") > separatorIndex)
			separatorIndex = command.lastIndexOf("\\");
		if (extensionIndex > separatorIndex)
			return null;

		var extensions = [".exe", ".com"];
		var localExecutable = findWindowsCommand(path, command, extensions);
		if (localExecutable != null)
			return null;

		extensions = [".cmd", ".bat"];
		var localBatch = findWindowsCommand(path, command, extensions);
		if (localBatch != null)
			return localBatch;

		var pathEntries = Sys.getEnv("PATH");
		if (pathEntries != null)
		{
			for (entry in pathEntries.split(";"))
			{
				entry = StringTools.trim(entry);
				if (entry.length > 1 && StringTools.startsWith(entry, "\"") && StringTools.endsWith(entry, "\""))
					entry = entry.substr(1, entry.length - 2);

				for (extension in [".exe", ".com"])
				{
					if (FileSystem.exists(Path.combine(entry, command + extension)))
						return null;
				}

				for (extension in [".cmd", ".bat"])
				{
					var candidate = Path.combine(entry, command + extension);
					if (FileSystem.exists(candidate))
						return FileSystem.fullPath(candidate);
				}
			}
		}

		return null;
	}

	private static function findWindowsCommand(path:String, command:String, extensions:Array<String>):String
	{
		if (isAbsolutePath(command))
		{
			for (extension in extensions)
			{
				var candidate = command + extension;
				if (FileSystem.exists(candidate))
					return candidate;
			}
			return null;
		}

		var relativePath = Path.combine(path == null ? "" : path, command);
		for (extension in extensions)
		{
			var candidate = relativePath + extension;
			if (FileSystem.exists(candidate))
				return FileSystem.fullPath(candidate);
		}

		for (extension in extensions)
		{
			var candidate = command + extension;
			if (FileSystem.exists(candidate))
				return FileSystem.fullPath(candidate);
		}

		return null;
	}

	private static function isAbsolutePath(path:String):Bool
	{
		return path != null
			&& (StringTools.startsWith(path, "\\")
				|| StringTools.startsWith(path, "/")
				|| ~/^[A-Za-z]:[\\\/]/.match(path));
	}

	private static function readOutput(input:Input, stream:String, target:Thread):Void
	{
		var readBuffer = Bytes.alloc(4096);
		var lineBuffer = new BytesBuffer();
		var hasLineData = false;
		var previousWasCarriageReturn = false;

		while (true)
		{
			try
			{
				var count = input.readBytes(readBuffer, 0, readBuffer.length);
				if (count == 0)
					break;

				for (i in 0...count)
				{
					var byte = readBuffer.get(i);
					if (byte == 10 || byte == 13)
					{
						if (byte == 10 && previousWasCarriageReturn)
						{
							previousWasCarriageReturn = false;
							continue;
						}

						if (hasLineData || byte == 10)
							target.sendMessage({stream: stream, line: lineBuffer.getBytes().toString(), done: false});

						lineBuffer = new BytesBuffer();
						hasLineData = false;
						previousWasCarriageReturn = byte == 13;
					}
					else
					{
						lineBuffer.addByte(byte);
						hasLineData = true;
						previousWasCarriageReturn = false;
					}
				}
			}
			catch (e:Eof)
			{
				break;
			}
			catch (e:Dynamic)
			{
				target.sendMessage({stream: stream, done: true, error: Std.string(e)});
				return;
			}
		}

		if (hasLineData)
			target.sendMessage({stream: stream, line: lineBuffer.getBytes().toString(), done: false});
		target.sendMessage({stream: stream, done: true});
	}

	private static function handleOutput(display:BuildProgressDisplay, stream:String, line:String, parseHaxeOutput:Bool):Void
	{
		if (line.indexOf("\r") > -1)
		{
			for (segment in line.split("\r"))
			{
				if (segment == "")
					continue;

				if (isReportedProgress(segment))
				{
					display.setReportedProgress(getReportedProgressPercent(segment));
				}
				else
				{
					handleOutputLine(display, stream, segment, parseHaxeOutput);
				}
			}
			return;
		}

		handleOutputLine(display, stream, line, parseHaxeOutput);
	}

	private static function handleOutputLine(display:BuildProgressDisplay, stream:String, line:String, parseHaxeOutput:Bool):Void
	{
		if (!parseHaxeOutput && isReportedProgress(line))
		{
			display.setReportedProgress(getReportedProgressPercent(line));
			return;
		}

		if (parseHaxeOutput)
		{
			if (StringTools.startsWith(line, "Typing "))
			{
				display.setActivity(display.verbose ? "Typing Haxe classes" : line.substr(7), true);
				if (!display.verbose)
					return;
			}
			else if (StringTools.startsWith(line, "Parsed "))
			{
				display.setActivity(display.verbose ? "Parsing Haxe modules" : "Parsing " + line.substr(7), false);
				if (!display.verbose)
					return;
			}
			else if (!display.verbose && isHaxeVerboseLine(line))
			{
				return;
			}
		}
		else if (StringTools.trim(line) != "")
		{
			if (!display.hasReportedProgress())
				display.setActivity("Building", false);
		}

		display.writeLine(stream, line);
	}

	private static function isHaxeVerboseLine(line:String):Bool
	{
		return StringTools.startsWith(line, "Classpath:")
			|| StringTools.startsWith(line, "Defines:")
			|| StringTools.startsWith(line, "Calling macro ")
			|| StringTools.startsWith(line, "Exiting macro ");
	}

	private static function isReportedProgress(line:String):Bool
	{
		return ~/^\s*\[[#=\- ]+\]\s*[0-9]+%/.match(stripAnsi(line));
	}

	private static function getReportedProgressPercent(line:String):Int
	{
		var cleanLine = stripAnsi(line);
		var pattern = ~/[0-9]+%/;
		if (!pattern.match(cleanLine))
			return 0;

		var percent = Std.parseInt(pattern.matched(0).substr(0, pattern.matched(0).length - 1));
		return percent == null ? 0 : percent;
	}

	private static function stripAnsi(line:String):String
	{
		return new EReg(String.fromCharCode(27) + "\\[[0-9;]*m", "g").replace(line, "");
	}
}

private class BuildProgressDisplay
{
	private static inline var BAR_WIDTH = 20;
	private static inline var UPDATE_INTERVAL = 0.12;
	private static inline var PLAIN_INTERVAL = 4.0;

	public var verbose(default, null):Bool;

	private var label:String;
	private var colorEnabled:Bool;
	private var interactive:Bool;
	private var ansi:Bool;
	private var unicode:Bool;
	private var activity:String;
	private var reportedProgress:Null<Int>;
	private var typingEvents:Int;
	private var started:Float;
	private var lastRender:Float;
	private var lastLineLength:Int;
	private var frame:Int;

	public function new(label:String, verbose:Bool, colorEnabled:Bool)
	{
		this.label = label;
		this.verbose = verbose;
		this.colorEnabled = colorEnabled && Sys.getEnv("NO_COLOR") == null;
		ansi = hasAnsiTerminal();
		interactive = hasInteractiveTerminal();
		unicode = supportsUnicode();
		activity = "Starting";
		reportedProgress = null;
		typingEvents = 0;
		started = Timer.stamp();
		lastRender = 0;
		lastLineLength = 0;
		frame = 0;
		render(true);
	}

	public function setActivity(value:String, isTyping:Bool):Void
	{
		activity = shorten(value, 78);
		reportedProgress = null;
		if (isTyping)
			typingEvents++;
	}

	public function setReportedProgress(percent:Int):Void
	{
		reportedProgress = percent < 0 ? 0 : percent > 100 ? 100 : percent;
		activity = "Compiler progress " + reportedProgress + "%";
	}

	public function hasReportedProgress():Bool
	{
		return reportedProgress != null;
	}

	public function tick():Void
	{
		render(false);
	}

	public function writeLine(stream:String, line:String):Void
	{
		clearLine();
		var output = line + "\n";
		if (stream == "stderr")
		{
			Sys.stderr().writeString(output);
			Sys.stderr().flush();
		}
		else
		{
			Sys.stdout().writeString(output);
			Sys.stdout().flush();
		}
		if (!verbose)
			render(true);
	}

	public function finish(success:Bool):Void
	{
		clearLine();
		var elapsed = formatElapsed(Timer.stamp() - started);
		var status = success ? (unicode ? "✓" : "OK") : (unicode ? "✗" : "FAILED");
		var summary = status + (label == "" ? "" : " " + label) + " in " + elapsed;
		if (typingEvents > 0)
			summary += " (" + typingEvents + " typing events)";
		Sys.println(colorize(summary, success ? "\x1b[32m" : "\x1b[31m"));
	}

	private function render(force:Bool):Void
	{
		var now = Timer.stamp();
		if (!force)
		{
			var interval = interactive ? UPDATE_INTERVAL : PLAIN_INTERVAL;
			if (now - lastRender < interval)
				return;
		}

		var spinner = getSpinner(frame);
		var bar = reportedProgress == null ? getBar(frame) : getProgressBar(reportedProgress);
		var line = (label == "" ? "" : "[" + label + "] ")
			+ spinner
			+ " "
			+ bar
			+ " "
			+ activity
			+ " "
			+ formatElapsed(now - started);
		if (typingEvents > 0)
			line += (unicode ? " · " : " | ") + typingEvents + " typing events";

		if (interactive)
		{
			writeProgressLine(line);
			lastLineLength = line.length;
			lastRender = now;
		}
		else
		{
			Sys.println(line);
			lastRender = now;
		}

		frame++;
	}

	private function writeProgressLine(line:String):Void
	{
		var text = reportedProgress == null ? colorize(line, "\x1b[36m") : line;
		if (ansi)
		{
			Sys.print("\r\x1b[2K" + text);
		}
		else
		{
			var padding = "";
			var count = lastLineLength - line.length;
			if (count > 0)
				for (_ in 0...count) padding += " ";
			Sys.print("\r" + text + padding);
		}
		Sys.stdout().flush();
	}

	private function clearLine():Void
	{
		if (!interactive)
			return;

		if (ansi)
		{
			Sys.print("\r\x1b[2K");
		}
		else
		{
			var padding = "";
			for (_ in 0...lastLineLength) padding += " ";
			Sys.print("\r" + padding + "\r");
		}
		Sys.stdout().flush();
		lastLineLength = 0;
	}

	private function getSpinner(index:Int):String
	{
		if (unicode)
		{
			var frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];
			return frames[index % frames.length];
		}

		var frames = ["|", "/", "-", "\\"];
		return frames[index % frames.length];
	}

	private function getBar(index:Int):String
	{
		var fill = unicode ? "━" : "=";
		var empty = unicode ? "─" : "-";
		var segmentSize = 3;
		var travel = BAR_WIDTH - segmentSize;
		var cycle = travel * 2;
		var position = index % cycle;
		if (position > travel)
			position = cycle - position;

		var bar = "[";
		for (i in 0...BAR_WIDTH)
			bar += i >= position && i < position + segmentSize ? fill : empty;
		return bar + "]";
	}

	private function getProgressBar(percent:Int):String
	{
		var full = Std.int(percent / 5);
		var hasHalf = percent % 5 >= 3 && full < BAR_WIDTH;
		var empty = BAR_WIDTH - full - (hasHalf ? 1 : 0);
		var bar = "[";

		for (_ in 0...full)
			bar += colorize("#", "\x1b[32m");
		if (hasHalf)
			bar += colorize("=", "\x1b[33m");
		for (_ in 0...empty)
			bar += colorize("-", "\x1b[31m");

		return bar + "]";
	}

	private function colorize(value:String, color:String):String
	{
		return ansi && colorEnabled ? color + value + "\x1b[0m" : value;
	}

	private function hasAnsiTerminal():Bool
	{
		var term = Sys.getEnv("TERM");
		return Sys.getEnv("WT_SESSION") != null
			|| Sys.getEnv("ANSICON") != null
			|| Sys.getEnv("ConEmuANSI") == "ON"
			|| (term != null && term != "" && term != "dumb")
			|| Sys.getEnv("TERM_PROGRAM") != null;
	}

	private function hasInteractiveTerminal():Bool
	{
		if (Sys.getEnv("CI") != null || Sys.getEnv("TERM") == "dumb")
			return false;

		return Sys.getEnv("WT_SESSION") != null
			|| Sys.getEnv("ANSICON") != null
			|| Sys.getEnv("ConEmuANSI") != null
			|| Sys.getEnv("TERM") != null
			|| Sys.getEnv("TERM_PROGRAM") != null;
	}

	private function supportsUnicode():Bool
	{
		if (!interactive)
			return false;

		if (System.hostPlatform == HostPlatform.WINDOWS)
		{
			var codePageProcess = new Process("cmd.exe", ["/d", "/c", "chcp"]);
			var codePageOutput = codePageProcess.stdout.readAll().toString();
			var codePageExitCode = codePageProcess.exitCode();
			codePageProcess.close();
			return codePageExitCode == 0 && ~/65001/.match(codePageOutput);
		}

		var encoding = (Sys.getEnv("LC_ALL") != null ? Sys.getEnv("LC_ALL") : "")
			+ " "
			+ (Sys.getEnv("LANG") != null ? Sys.getEnv("LANG") : "");
		encoding = encoding.toLowerCase();
		return encoding.indexOf("utf-8") > -1 || encoding.indexOf("utf8") > -1;
	}

	private function shorten(value:String, maxLength:Int):String
	{
		if (value == null)
			return "";
		if (value.length > maxLength)
			return "..." + value.substr(value.length - maxLength + 3);
		return value;
	}

	private function formatElapsed(seconds:Float):String
	{
		var total = Std.int(seconds);
		var minutes = Std.int(total / 60);
		var remaining = total % 60;
		return (minutes < 10 ? "0" : "") + minutes + ":" + (remaining < 10 ? "0" : "") + remaining;
	}
}
