import { getDatabase } from '@netlify/database';

// 호출을 허용하는 함수와 인자 순서
const FN = {
  enter_room: ['p_code', 'p_nickname'],
  reset_room: ['p_token'],
  set_ready: ['p_token', 'p_ready'],
  start_voting: ['p_token', 'p_titles'],
  cast_vote: ['p_token', 'p_award', 'p_nominee', 'p_reason'],
  close_voting: ['p_token'],
  get_state: ['p_token'],
};

const reply = (body, status = 200) =>
  Response.json(body, { status, headers: { 'cache-control': 'no-store' } });
const fail = (message, status = 400) => reply({ data: null, error: { message } }, status);

export default async (req) => {
  if (req.method !== 'POST') return fail('허용되지 않는 요청입니다.', 405);
  try {
    const { name, args = {} } = await req.json();
    if (!Object.hasOwn(FN, name)) return fail('알 수 없는 요청입니다.', 404);
    const marks = FN[name].map((_, i) => `$${i + 1}`).join(', ');
    const { rows } = await getDatabase().pool.query(
      `select ${name}(${marks}) as result`, FN[name].map((k) => args[k] ?? null));
    return reply({ data: rows[0].result || null, error: null });
  } catch (e) {
    if (e.code === 'P0001') return fail(e.message);          // SQL 함수의 안내 문구
    if (e.code === '23505') return fail('이미 사용 중인 닉네임입니다.');
    console.error(e);
    return fail('처리 중 오류가 발생했습니다.', 500);
  }
};

export const config = { path: '/api' };
