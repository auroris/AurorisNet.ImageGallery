using ImageMagick;
using Microsoft.Extensions.Logging;
using System;
using System.IO;
using Trinet.Core.IO.Ntfs;
using System.Threading.Tasks;
using System.Collections.Generic;

namespace ImageGallery.Workers
{
	/// <summary>
	/// Generates thumbnails and icons for image files using ImageMagick.
	/// <list type="bullet">
	///   <item><description>
	///     <b>Thumbnail</b> — the image is cropped to the best-fit aspect ratio (landscape 4:3 or
	///     portrait 8:9) centred on the subject, then scaled to the configured thumbnail dimensions.
	///     The ratio is chosen for the image as its EXIF orientation shows it, and the thumbnail is
	///     stored upright. Written to the file's NTFS alternate data stream.
	///   </description></item>
	///   <item><description>
	///     <b>Icon</b> — the image is scaled down to icon dimensions without cropping.
	///     Written to the file's NTFS alternate data stream.
	///   </description></item>
	/// </list>
	/// </summary>
	public class ImageWorker(ILogger<ImageWorker> logger)
	{
		/// <summary>
		/// Processes an image file asynchronously, generating either a cropped thumbnail or a
		/// scaled icon depending on <paramref name="type"/>, and writing it to the file's NTFS
		/// alternate data stream. Also extracts IPTC metadata (title, caption) from the file.
		/// </summary>
		/// <param name="file">The image file to process.</param>
		/// <param name="progress">Progress tracker for this directory's processing run.</param>
		/// <param name="type">Whether to produce a thumbnail or an icon.</param>
		/// <returns>A <see cref="MediaResult"/> populated with metadata and dimension information.</returns>
		public async Task<MediaResult> ProcessAsync(FileInfo file, ProgressWorker progress, Media.Type type)
		{
			MediaResult result = new MediaResult();
			result.File = file;
			result.Updated = file.LastWriteTime;
			result.Duration = 0;

			Dictionary<string, string> metaDic = Media.GetMeta(file, logger);
			result.Title = metaDic.ContainsKey("Object Name") ? metaDic["Object Name"] : file.Name;
			result.Caption = metaDic.ContainsKey("Caption/Abstract") ? metaDic["Caption/Abstract"] : result.Caption;
			result.Type = type;

			// Make the thumbnail
			if (type == Media.Type.Thumb)
			{
				await Task.Run(() =>
				{
					try
					{
						using MagickImage image = new MagickImage(file.FullName);
						(result.Width, result.Height) = GetDisplayDimensions(image);

						// Compute new dimensions for the shape the browser shows, which EXIF orientation may have turned
						Media.Dimension imageCrop = Media.GetCroppedThumbnailDimensions(result.Width, result.Height, true);

						// Crop and resize the stored pixels. A quarter turn swaps their axes.
						bool quarterTurn = IsQuarterTurn(image);
						image.Crop(quarterTurn
							? new MagickGeometry(imageCrop.CropTop, imageCrop.CropLeft, (uint)imageCrop.CropHeight, (uint)imageCrop.CropWidth)
							: new MagickGeometry(imageCrop.CropLeft, imageCrop.CropTop, (uint)imageCrop.CropWidth, (uint)imageCrop.CropHeight));

						// Resize image to thumbnail
						MagickGeometry thumbSize = quarterTurn
							? new MagickGeometry((uint)imageCrop.Height, (uint)imageCrop.Width)
							: new MagickGeometry((uint)imageCrop.Width, (uint)imageCrop.Height);
						thumbSize.IgnoreAspectRatio = false;
						image.Resize(thumbSize);

						// Store the thumbnail upright. It is small by now, so the turn costs little.
						image.AutoOrient();

						// Write the thumbnail to disk
						using (FileStream writeStream = file.GetAlternateDataStream(Media.GetThumbName(file), FileMode.Create).OpenWrite())
						{
							image.Write(writeStream);
						}

						progress.FinishedWork(file.FullName);
					}
					catch (IOException ex) when (IsDiskFull(ex))
					{
						logger.LogError(ex, "Disk full while writing thumbnail for image {Path} on volume {Volume}",
							file.FullName, Path.GetPathRoot(file.FullName));
						throw;
					}
					catch (IOException ex)
					{
						logger.LogError(ex, "I/O error writing thumbnail ADS for image {Path}. Verify the volume " +
							"supports NTFS alternate data streams and the app has write permission", file.FullName);
						throw;
					}
					catch (MagickException ex)
					{
						// ImageMagick cannot read or convert this file. Its folder is served without it.
						logger.LogWarning(ex, "No thumbnail for image {Path}, which cannot be read", file.FullName);
						result.PreviewUnavailable = true;
						progress.FinishedWork(file.FullName);
					}
					catch (Exception ex)
					{
						logger.LogError(ex, "Failed to generate thumbnail for image {Path}", file.FullName);
						throw;
					}
				});
			}

			if (type == Media.Type.Icon)
			{
				await Task.Run(() =>
				{
					try
					{
						using MagickImage image = new MagickImage(file.FullName);
						(result.Width, result.Height) = GetDisplayDimensions(image);

						// Resize image to icon
						MagickGeometry iconSize = new MagickGeometry((uint)Configuration.Get.Image.Icon.Width, (uint)Configuration.Get.Image.Icon.Height);
						iconSize.IgnoreAspectRatio = false;
						image.Resize(iconSize);

						// Write the icon to disk
						using (FileStream writeStream = file.GetAlternateDataStream(Media.GetIconName(file), FileMode.Create).OpenWrite())
						{
							image.Write(writeStream);
						}

						progress.FinishedWork(file.FullName);
					}
					catch (IOException ex) when (IsDiskFull(ex))
					{
						logger.LogError(ex, "Disk full while writing icon for image {Path} on volume {Volume}",
							file.FullName, Path.GetPathRoot(file.FullName));
						throw;
					}
					catch (IOException ex)
					{
						logger.LogError(ex, "I/O error writing icon ADS for image {Path}. Verify the volume " +
							"supports NTFS alternate data streams and the app has write permission", file.FullName);
						throw;
					}
					catch (MagickException ex)
					{
						// ImageMagick cannot read or convert this file. The folder it stands for is listed without an icon.
						logger.LogWarning(ex, "No icon for image {Path}, which cannot be read", file.FullName);
						result.PreviewUnavailable = true;
						progress.FinishedWork(file.FullName);
					}
					catch (Exception ex)
					{
						logger.LogError(ex, "Failed to generate icon for image {Path}", file.FullName);
						throw;
					}
				});
			}

			return result;
		}

		internal static (int Width, int Height) GetDisplayDimensions(MagickImage image)
		{
			// Browsers apply EXIF orientation to the original; quarter turns swap its axes.
			return IsQuarterTurn(image)
				? ((int)image.Height, (int)image.Width)
				: ((int)image.Width, (int)image.Height);
		}

		private static bool IsQuarterTurn(MagickImage image)
		{
			return image.Orientation is Orientation.LeftTop or Orientation.RightTop
				or Orientation.RightBottom or Orientation.LeftBottom;
		}

		/// <summary>
		/// Returns true if the IOException represents a disk-full condition
		/// (ERROR_DISK_FULL 0x70 or ERROR_HANDLE_DISK_FULL 0x27).
		/// </summary>
		private static bool IsDiskFull(IOException ex)
		{
			const int ERROR_DISK_FULL = unchecked((int)0x80070070);
			const int ERROR_HANDLE_DISK_FULL = unchecked((int)0x80070027);
			return ex.HResult == ERROR_DISK_FULL || ex.HResult == ERROR_HANDLE_DISK_FULL;
		}
    }
}
