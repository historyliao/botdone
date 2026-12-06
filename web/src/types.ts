export interface Identity {
  role: string;
  specialty: string;
  projectID?: string;
  sourceMemberID?: string;
}
export interface Member {
  connection?: string;
  id: string;
  name: string;
  host: string;
  user: string;
  port: string;
  sshIdentity?: string;
  identityFile: string;
  backend: string;
  codexPath: string;
  dshPath: string;
  dshProfile: string;
  directory: string;
  daemonURL: string;
  identity: Identity;
}
export interface Binding {
  id: string;
  runtimeID: string;
  name: string;
  role: string;
  specialty: string;
}
export interface Work {
  actions?: string[];
  id: string;
  title: string;
  detail: string;
  assigneeID: string;
  status: string;
  note: string;
}
export interface Project {
  id: string;
  name: string;
  goal: string;
  acceptance: string;
  directory: string;
  managerID: string;
  status: string;
  members: Binding[];
  items: Work[];
  activity: { id: string; text: string; date: string | number }[];
}
export interface Message {
  id: string;
  role: string;
  text: string;
  kind: string;
  sessionID: string;
  at: string;
}
export interface Permission {
  presentation?: {
    title: string;
    reason?: string;
    command?: string;
    files?: string[];
  };
  choices?: { optionId: string; name: string }[];
  id: string;
  method: string;
  params: {
    questions?: { id: string; question: string; header?: string }[];
    [key: string]: unknown;
  };
}
export interface Session {
  id: string;
  title: string;
  preview?: string;
  createdAt: string;
  updatedAt: string;
  environment?: string;
  foreign?: boolean;
}
export interface Runtime {
  sessions?: Session[];
  viewedSessionID?: string;
  chat?: ChatEntry[];
  actions?: string[];
  id: string;
  connected: boolean;
  desired: boolean;
  busy: boolean;
  running: boolean;
  uncertain: boolean;
  status: string;
  error: string;
  runID: string;
  sessionID: string;
  permissions: Record<string, Permission>;
  messages: Message[];
  draft: string;
}
export interface State {
  members: Record<string, Member>;
  projects: Record<string, Project>;
  runtimes: Record<string, Runtime>;
}
export const initial: State = { members: {}, projects: {}, runtimes: {} };
export const labels: Record<string, string> = {
  planning: "待规划",
  active: "进行中",
  completed: "已完成",
  archived: "已归档",
  todo: "待执行",
  submitting: "提交中",
  running: "执行中",
  review: "待验收",
  accepted: "已通过",
  uncertain: "结果待确认",
};
export interface ToolView {
  id: string;
  title: string;
  status: string;
  command?: string;
  output?: string;
  files?: string[];
  details: string;
}
export interface ChatEntry {
  id: string;
  kind: string;
  message?: Message;
  tools?: ToolView[];
  summary?: string;
  active?: boolean;
  failed?: boolean;
}
