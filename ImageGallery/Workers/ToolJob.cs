using Microsoft.Win32.SafeHandles;
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace ImageGallery.Workers
{
	/// <summary>
	/// A Windows job object that confines one FFmpeg process. Windows ends the process when the job closes, which
	/// includes the gallery exiting for any reason. Inside the job the process cannot start another process, and its
	/// memory is capped when a limit is given.
	/// </summary>
	internal sealed class ToolJob : IDisposable
	{
		private const int ExtendedLimitInformation = 9;
		private const uint LimitActiveProcess = 0x0008;
		private const uint LimitProcessMemory = 0x0100;
		private const uint LimitDieOnUnhandledException = 0x0400;
		private const uint LimitKillOnJobClose = 0x2000;

		private readonly JobHandle handle;

		/// <param name="memoryLimitMegabytes">The most memory the process may commit. Zero sets no cap.</param>
		public ToolJob(long memoryLimitMegabytes)
		{
			handle = CreateJobObjectW(IntPtr.Zero, null);
			if (handle.IsInvalid)
				throw new Win32Exception();

			var limits = new ExtendedLimits();
			// The process itself fills the one place, so a process it tries to start is refused. A crash ends the
			// process at once, with no error dialog to wait on.
			limits.Basic.ActiveProcessLimit = 1;
			limits.Basic.LimitFlags = LimitKillOnJobClose | LimitActiveProcess | LimitDieOnUnhandledException;
			if (memoryLimitMegabytes > 0)
			{
				limits.Basic.LimitFlags |= LimitProcessMemory;
				limits.ProcessMemoryLimit = checked((nuint)(memoryLimitMegabytes * 1024 * 1024));
			}

			if (!SetInformationJobObject(handle, ExtendedLimitInformation, ref limits, (uint)Marshal.SizeOf<ExtendedLimits>()))
			{
				var error = new Win32Exception();
				handle.Dispose();
				throw error;
			}
		}

		/// <summary>
		/// Puts a started process in the job. A process that Windows refuses to add is stopped, so no tool runs
		/// outside a job.
		/// </summary>
		public void Confine(Process process)
		{
			if (AssignProcessToJobObject(handle, process.SafeHandle))
				return;

			var error = new Win32Exception();
			// Windows refuses a process that has ended already. That one needs no job.
			if (process.HasExited)
				return;

			process.Kill();
			throw new InvalidOperationException($"Could not confine {process.StartInfo.FileName} to a job object.", error);
		}

		public void Dispose() => handle.Dispose();

		private sealed class JobHandle() : SafeHandleZeroOrMinusOneIsInvalid(true)
		{
			protected override bool ReleaseHandle() => CloseHandle(handle);
		}

		// JOBOBJECT_BASIC_LIMIT_INFORMATION
		[StructLayout(LayoutKind.Sequential)]
		private struct BasicLimits
		{
			public long PerProcessUserTimeLimit;
			public long PerJobUserTimeLimit;
			public uint LimitFlags;
			public nuint MinimumWorkingSetSize;
			public nuint MaximumWorkingSetSize;
			public uint ActiveProcessLimit;
			public nuint Affinity;
			public uint PriorityClass;
			public uint SchedulingClass;
		}

		// IO_COUNTERS
		[StructLayout(LayoutKind.Sequential)]
		private struct IoCounters
		{
			public ulong ReadOperationCount;
			public ulong WriteOperationCount;
			public ulong OtherOperationCount;
			public ulong ReadTransferCount;
			public ulong WriteTransferCount;
			public ulong OtherTransferCount;
		}

		// JOBOBJECT_EXTENDED_LIMIT_INFORMATION
		[StructLayout(LayoutKind.Sequential)]
		private struct ExtendedLimits
		{
			public BasicLimits Basic;
			public IoCounters Io;
			public nuint ProcessMemoryLimit;
			public nuint JobMemoryLimit;
			public nuint PeakProcessMemoryUsed;
			public nuint PeakJobMemoryUsed;
		}

		[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
		private static extern JobHandle CreateJobObjectW(IntPtr attributes, string name);

		[DllImport("kernel32.dll", SetLastError = true)]
		[return: MarshalAs(UnmanagedType.Bool)]
		private static extern bool SetInformationJobObject(JobHandle job, int informationClass, ref ExtendedLimits information, uint length);

		[DllImport("kernel32.dll", SetLastError = true)]
		[return: MarshalAs(UnmanagedType.Bool)]
		private static extern bool AssignProcessToJobObject(JobHandle job, SafeProcessHandle process);

		[DllImport("kernel32.dll", SetLastError = true)]
		[return: MarshalAs(UnmanagedType.Bool)]
		private static extern bool CloseHandle(IntPtr handle);
	}
}
