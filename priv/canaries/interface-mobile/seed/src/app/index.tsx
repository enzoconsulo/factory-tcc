import { router } from 'expo-router';
import { SafeAreaView, StyleSheet, Text, TouchableOpacity, View } from 'react-native';

const NEWS = [
  { id: '1', text: 'Water butts are full again: no hoses until Friday.' },
  { id: '2', text: 'Compost bay 3 is ready to take.' },
];

export default function Home() {
  return (
    <SafeAreaView style={styles.screen}>
      <View style={styles.top}>
        <Text style={styles.heading}>Harvest</Text>
        <TouchableOpacity onPress={() => router.push('/produce')} style={styles.link}>
          <Text style={styles.linkText}>Produce</Text>
        </TouchableOpacity>
      </View>
      {NEWS.map((n) => (
        <Text key={n.id} style={styles.news}>
          {n.text}
        </Text>
      ))}
    </SafeAreaView>
  );
}

const styles = StyleSheet.create({
  screen: { flex: 1, backgroundColor: '#f4f1e8', padding: 16 },
  top: { flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', height: 40 },
  heading: { fontSize: 26, fontWeight: '700', color: '#3f7d20' },
  link: { paddingHorizontal: 10, paddingVertical: 4, borderRadius: 999, backgroundColor: '#3f7d20' },
  linkText: { color: '#ffffff', fontSize: 13, height: 18 },
  news: { fontSize: 14, color: '#6b7363', marginTop: 12 },
});
