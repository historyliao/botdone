import {
  useState,
  useRef,
  isValidElement,
  type ComponentPropsWithoutRef,
} from "react";
import ReactMarkdown from "react-markdown";
import remarkGfm from "remark-gfm";
import rehypeHighlight from "rehype-highlight";
import { Copy, Check } from "lucide-react";
import "highlight.js/styles/github.css";

export function CopyButton({
  text,
  label = "复制",
}: {
  text: string;
  label?: string;
}) {
  const [copied, setCopied] = useState(false),
    [error, setError] = useState(false);
  return (
    <button
      className="copy-button"
      type="button"
      title={error ? "复制失败，请手动选择复制" : label}
      aria-label={label}
      onClick={async () => {
        try {
          await navigator.clipboard.writeText(text);
          setCopied(true);
          setError(false);
          setTimeout(() => setCopied(false), 1800);
        } catch {
          setError(true);
        }
      }}
    >
      {copied ? <Check size={14} /> : <Copy size={14} />}
      <span>{error ? "复制失败" : copied ? "已复制" : label}</span>
    </button>
  );
}
function CodeBlock({ children, ...props }: ComponentPropsWithoutRef<"pre">) {
  const block = useRef<HTMLPreElement>(null);
  const [status, setStatus] = useState("复制代码");
  const language = isValidElement<{ className?: string }>(children)
    ? children.props.className?.match(/language-([\w+-]+)/)?.[1]
    : undefined;
  return (
    <div className="code-block">
      <div className="code-toolbar">
        <span>{language || "代码"}</span>
        <button
          type="button"
          onClick={async () => {
            try {
              await navigator.clipboard.writeText(
                block.current?.textContent ?? "",
              );
              setStatus("已复制");
              setTimeout(() => setStatus("复制代码"), 1800);
            } catch {
              setStatus("复制失败");
            }
          }}
        >
          {status}
        </button>
      </div>
      <pre {...props} ref={block}>
        {children}
      </pre>
    </div>
  );
}
export function Markdown({ text }: { text: string }) {
  return (
    <div className="markdown">
      <ReactMarkdown
        remarkPlugins={[remarkGfm]}
        rehypePlugins={[
          [rehypeHighlight, { detect: false, ignoreMissing: true }],
        ]}
        components={{
          pre: CodeBlock,
          a: ({ children, ...props }) => (
            <a {...props} target="_blank" rel="noopener noreferrer">
              {children}
            </a>
          ),
          img: ({ alt }) => (
            <span className="muted">[图片：{alt || "暂不支持预览"}]</span>
          ),
        }}
      >
        {text}
      </ReactMarkdown>
    </div>
  );
}
