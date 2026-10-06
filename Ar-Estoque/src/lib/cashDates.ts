const timeZone = 'America/Sao_Paulo';

export function businessToday(date = new Date()): string {
  const values = new Intl.DateTimeFormat('en-CA', {
    timeZone, year: 'numeric', month: '2-digit', day: '2-digit',
  }).formatToParts(date);
  const part = (type: Intl.DateTimeFormatPartTypes) => values.find(value => value.type === type)?.value ?? '';
  return `${part('year')}-${part('month')}-${part('day')}`;
}

export function cashEventDate(value: string): string {
  return new Intl.DateTimeFormat('pt-BR', { timeZone, year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date(value));
}

export function cashEventTime(value: string): string {
  return new Intl.DateTimeFormat('pt-BR', { timeZone, hour: '2-digit', minute: '2-digit' }).format(new Date(value));
}

export function cashEventDateTime(value: string): string {
  return `${cashEventDate(value)} ${cashEventTime(value)}`;
}

export function businessDateTime(date = new Date()): string {
  return `${businessToday(date)}T${cashEventTime(date.toISOString())}`;
}
export function cashDuration(openedAt: string, closedAt?: string): string {
  const hours = Math.max(0, Math.floor(((closedAt ? new Date(closedAt) : new Date()).getTime() - new Date(openedAt).getTime()) / 3600000));
  const days = Math.floor(hours / 24);
  return `${days} ${days === 1 ? 'dia' : 'dias'} e ${hours % 24} ${hours % 24 === 1 ? 'hora' : 'horas'}`;
}
