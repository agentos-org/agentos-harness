import {
  AppWindow, Braces, File, FileArchive, FileCode2, FileImage, FileMusic, FileSpreadsheet,
  FileText, FileVideo, Package, Presentation,
} from 'lucide-react';

const fileIcons = [
  { extension: /\.app$/i, icon: AppWindow, color: 'accent' },
  { extension: /\.(png|jpe?g|webp|gif|bmp|avif|ico|svg|tiff?)$/i, icon: FileImage, color: 'accent' },
  { extension: /\.(mp3|m4a|aac|ogg|opus|wav|flac|aiff)$/i, icon: FileMusic, color: 'accent' },
  { extension: /\.(mp4|m4v|mov|webm|mkv|avi|ogv)$/i, icon: FileVideo, color: 'accent' },
  { extension: /\.(zip|gz|tar|rar|7z|bz2|xz|tgz)$/i, icon: FileArchive, color: 'archive' },
  { extension: /\.(csv|xls[xm]?|numbers|tsv|ods)$/i, icon: FileSpreadsheet, color: 'sheet' },
  { extension: /\.(ppt[xm]?|pps[xm]?|key|odp)$/i, icon: Presentation, color: 'slides' },
  { extension: /\.(json|ya?ml|toml)$/i, icon: Braces, color: 'accent' },
  { extension: /\.(tsx?|jsx?|c|cpp|swift|rs|py|dart|html?|css|go|java|sh)$/i, icon: FileCode2, color: 'accent' },
  { extension: /\.pdf$/i, icon: FileText, color: 'pdf' },
  { extension: /\.(doc[xm]?|txt|rtf|md|markdown|pages|odt)$/i, icon: FileText, color: 'accent' },
  { extension: /\.(dmg|pkg|msi|exe)$/i, icon: Package, color: 'archive' },
];

export function DesktopFileIcon({ name, directory }: { name: string; directory: boolean }) {
  if (directory && !/\.app$/i.test(name)) {
    return <svg aria-hidden="true" className="desktop-file-icon" viewBox="0 0 24 24">
      <path
        fill="var(--file-folder-back)"
        d="M4 4h4.1a1.5 1.5 0 0 1 1.1.5l1.4 1.5H20a1.5 1.5 0 0 1 1.5 1.5v9H2.5v-11A1.5 1.5 0 0 1 4 4Z"
      />
      <path fill="var(--file-folder-edge)" d="M4.4 8.35h15.2a1 1 0 0 1 1 1v2H3.4v-2a1 1 0 0 1 1-1Z" />
      <path
        fill="var(--file-folder-front)"
        d="M2.7 9.55h18.6a1.4 1.4 0 0 1 1.38 1.68l-1.54 8.33a1.5 1.5 0 0 1-1.48 1.24H4.34a1.5 1.5 0 0 1-1.48-1.24l-1.54-8.33A1.4 1.4 0 0 1 2.7 9.55Z"
      />
    </svg>;
  }

  const style = fileIcons.find(({ extension }) => extension.test(name));
  const Icon = style?.icon ?? File;
  return <Icon aria-hidden="true" className="desktop-file-icon" data-color={style?.color} strokeWidth={1.65} />;
}
